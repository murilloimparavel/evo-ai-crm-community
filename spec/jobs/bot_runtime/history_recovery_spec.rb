# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Bot runtime history recovery', type: :job do
  let(:agent_id) { SecureRandom.uuid }
  let(:bot) { AgentBot.create!(name: 'Synthetic', outgoing_url: "https://example.test/api/v1/a2a/#{agent_id}") }
  let(:conversation) { create(:conversation, status: :open) }
  let(:inbox) { conversation.inbox }
  let(:requests) { [] }
  let(:client) { instance_double(AgentBots::SessionSyncHttpClient) }

  before do
    allow(AgentBots::SessionSyncRateLimiter).to receive(:acquire_delay).and_return(0)
    allow(BotRuntime::Config).to receive(:enabled?).and_return(true)
    allow(AgentBots::SessionSyncHttpClient).to receive(:new).and_return(client)
    allow(client).to receive(:request) do |_method, path, payload, **_options|
      requests << [path, payload] if path.end_with?('/events')
      instance_double(Net::HTTPResponse, code: '201')
    end
    allow(BotRuntime::DeliverPendingEventJob).to receive(:perform_later)
    allow(BotRuntime::ProcessMessageEventJob).to receive(:perform_later)
    expect(BotRuntime::Client).not_to receive(:new)
    AgentBotInbox.create!(inbox: inbox, agent_bot: bot, status: :active, allowed_conversation_statuses: ['pending'])
    inbox.reload
  end

  def incoming(text, private_note: false)
    message = create(:message, conversation: conversation, content: text, private: private_note)
    journal = BotRuntime::MessageEvent.find_by!(message_id: message.id)
    BotRuntime::ProcessMessageEventJob.new.perform(journal.id)
    message
  end

  it 'retains five separate public occurrences, including repeated text, and excludes private notes on replay' do
    expect(AgentBots::SessionSyncJob).not_to receive(:perform_async)
    messages = ['A', 'B', 'C', 'C', 'D'].map { |text| incoming(text) }
    note = incoming('private', private_note: true)
    expect(BotRuntime::Delivery.exists?(message_id: note.id)).to be(false)
    messages.each do |message|
      delivery = BotRuntime::Delivery.find_by!(message_id: message.id)
      expect(delivery.skipped_reason).to start_with('conversation_gate:')
      2.times { BotRuntime::DeliverPendingEventJob.new.perform(delivery.id) }
      expect(delivery.reload.skipped_at).to be_present
      expect(delivery.delivered_at).to be_nil
      expect(delivery.skipped_reason).to start_with('history_synced:conversation_gate:')
    end
    expect(requests.map(&:first).uniq).to eq(["/api/v1/sessions/#{conversation.id}_#{agent_id}/events"])
    expect(requests.map(&:last)).to eq(messages.map do |message|
      { author: 'user', role: 'user', timestamp: message.created_at.to_f, user_id: conversation.contact_id.to_s,
        content: message.content, invocation_id: "crm-message-#{message.id}" }
    end)
  end

  it 'keeps the persisted history route after a lost response, even when the conversation reopens for AI' do
    message = incoming('Teste de confirmação')
    delivery = BotRuntime::Delivery.find_by!(message_id: message.id)
    bodies = []
    allow(client).to receive(:request) do |_method, _path, body, **_opts|
      bodies << body
      raise Net::ReadTimeout if bodies.one?

      instance_double(Net::HTTPResponse, code: '200')
    end
    job = BotRuntime::DeliverPendingEventJob.new
    job.perform(delivery.id)
    expect(delivery.reload.skipped_at).to be_nil
    expect(delivery.last_error).to be_present
    conversation.update_column(:status, Conversation.statuses.fetch('pending'))
    delivery.update!(next_attempt_at: 1.second.ago)
    job.perform(delivery.id)
    expect(delivery.reload.skipped_at).to be_present
    expect(delivery.last_error).to be_nil
    expect(bodies.length).to eq(2)
    expect(bodies.first).to eq(bodies.last)
  end

  it 'keeps rate-limited history pending and never dispatches a reply' do
    message = incoming('Teste de espera')
    delivery = BotRuntime::Delivery.find_by!(message_id: message.id)
    allow(AgentBots::SessionSyncRateLimiter).to receive(:acquire_delay).and_return(2, 0)
    job = BotRuntime::DeliverPendingEventJob.new
    job.perform(delivery.id)
    expect(delivery.reload.skipped_at).to be_nil
    expect(delivery.next_attempt_at).to be > Time.current
    expect(requests).to be_empty
    delivery.update!(next_attempt_at: 1.second.ago)
    job.perform(delivery.id)
    expect(requests.length).to eq(1)
  end

  it 'recovers a turn blocked by a real label after delegation without changing its author' do
    conversation.update_column(:status, Conversation.statuses.fetch('pending'))
    message = incoming('Mensagem aguardando envio')
    delivery = BotRuntime::Delivery.find_by!(message_id: message.id)
    expect(delivery.skipped_reason).to be_nil
    label = Label.create!(title: 'bloquear-ia')
    inbox.agent_bot_inbox.update!(ignored_label_ids: [label.id])
    conversation.label_list.add(label.title)
    conversation.save!
    BotRuntime::DeliverPendingEventJob.new.perform(delivery.id)
    expect(delivery.reload.skipped_reason).to start_with('history_synced:conversation_gate:ignored_label')
    expect(delivery.skipped_at).to be_present
    expect(requests.map(&:last)).to contain_exactly(hash_including(author: 'user', invocation_id: "crm-message-#{message.id}"))
  end

  it 'does not disclose a pending message to a replacement bot' do
    message = incoming('Somente para a sessão original')
    delivery = BotRuntime::Delivery.find_by!(message_id: message.id)
    replacement = AgentBot.create!(name: 'Other', outgoing_url: "https://example.test/api/v1/a2a/#{SecureRandom.uuid}")
    inbox.agent_bot_inbox.update!(agent_bot: replacement)
    BotRuntime::DeliverPendingEventJob.new.perform(delivery.id)
    expect(delivery.reload.skipped_reason).to eq('bot_assignment_changed')
    expect(requests).to be_empty
  end
end
