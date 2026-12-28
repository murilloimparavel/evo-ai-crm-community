# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Sofia P0 synthetic conversation journeys', type: :request do
  let(:channel) { Channel::WebWidget.create!(website_url: 'https://journeys.test.example.com') }
  let(:inbox) { Inbox.create!(name: 'Sofia P0 journeys', channel: channel) }
  let(:contact) { Contact.create!(name: 'Synthetic journey contact', email: "journey-#{SecureRandom.hex(4)}@test.com") }
  let(:contact_inbox) { ContactInbox.create!(inbox: inbox, contact: contact, source_id: SecureRandom.hex(8)) }
  let(:conversation) do
    Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox, status: :pending)
  end
  let(:human_user) { User.create!(name: 'Synthetic agent', email: "agent-#{SecureRandom.hex(4)}@test.com") }

  let(:bot) { AgentBot.create!(name: 'Synthetic Sofia') }
  let!(:binding_record) { AgentBotInbox.create!(inbox: inbox, agent_bot: bot, allowed_conversation_statuses: ['pending']) }

  before do
    allow(BotRuntime::Config).to receive(:enabled?).and_return(false)
    allow(BotRuntime::Config).to receive(:secret).and_return(nil)
    inbox.reload
  end

  # Use only the SELECT from the aggregator under the current test transaction.
  def monitor_row
    sql = File.read(ENV.fetch('SOFIA_MONITOR_SQL')).split('WITH incoming AS (').fetch(1).split('ROLLBACK;').first
    sql = sql.gsub(":'lookback_days'", '45').gsub(":'sla_minutes'", '10')
    rows = ActiveRecord::Base.connection.select_values("WITH incoming AS (#{sql}")
    rows.map { |row| JSON.parse(row) }.find { |row| row.fetch('conversation') == conversation.display_id }
  end

  def incoming(text)
    Message.create!(inbox: inbox, conversation: conversation, message_type: :incoming, sender: contact, content: text)
  end

  def captured_activity_params
    captured = []
    allow(Conversations::ActivityMessageJob).to receive(:perform_later) do |_record, params|
      captured << params
      instance_double(ActiveJob::Base, successfully_enqueued?: true, job_id: 'journey-job')
    end
    captured
  end

  def automation_handler
    Class.new do
      include AutomationRules::ConversationActionHandlers

      def initialize(conversation)
        @conversation = conversation
      end

      public :add_label
    end.new(conversation)
  end

  it 'keeps resolved bed and address follow-ups safe until an explicit human handoff' do
    conversation.update!(status: :resolved, label_list: %w[crcn_ia_conversando reserva])

    automation_handler.send(:remove_label, %w[crcn_ia_conversando crcn_humano_atendendo])
    bed_message = incoming('São quatro camas individuais ou existe cama de casal?')
    greeting = incoming('Bom dia')
    address_message = incoming('Onde posso pagar o saldo pessoalmente?')

    expect(conversation.reload).to be_pending
    expect(conversation.assignee_id).to be_nil
    expect(binding_record.processing_block_reason(conversation)).to be_nil
    [bed_message, greeting, address_message].each do |msg|
      msg.update!(created_at: 15.minutes.ago)
      BotRuntime::Delivery.create!(message: msg, agent_bot: bot, skipped_at: Time.current,
                                   attempts: 5, skipped_reason: 'turn_quarantined:turn_quarantined')
    end
    expect(BotRuntime::Delivery.review_required.where(agent_bot: bot).count).to eq(3)
    expect(BotRuntime::Delivery.due.where(agent_bot: bot)).to be_empty
    if ENV['SOFIA_MONITOR_SQL']
      expect(monitor_row).to include('inputs' => 3, 'signal' => 'quarantined', 'owner' => 'pending')
    end
    automation_handler.add_label(%w[crcn_humano_atendendo])
    activity = captured_activity_params
    conversation.bot_handoff!

    expect(conversation.reload).to be_open
    expect(conversation.label_list).to include('crcn_humano_atendendo')
    expect(conversation.label_list).not_to include('crcn_ia_conversando')
    expect(activity.map { |attrs| attrs.dig(:content_attributes, :handoff_type) }).to include('bot_to_human')
    expect(conversation.messages.outgoing).to be_empty
  end

  it 'preserves human ownership through a mid-response open, conflicting labels, new reservation messages, and explicit return' do
    conversation.update!(label_list: %w[crcn_ia_conversando pos_venda])
    source = incoming('Posso usar carta de crédito para mudar as datas?')
    source.update!(created_at: 15.minutes.ago)
    incoming('Também quero outro apartamento no mesmo período.')
    expect(conversation.reload).to be_pending

    activity = captured_activity_params
    # Reproduce the observed system transition without assuming its origin.
    conversation.update!(status: :open)
    expect(binding_record.processing_block_reason(conversation.reload)).to be_present
    post "/webhooks/bot_runtime/postback/#{conversation.display_id}",
         params: { content: 'stale', force: true, runtime_delivery_id: 'case:0',
                   source_message_ids: [source.id], source_agent_bot_id: bot.id }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['code']).to eq('ERR_STALE_TURN')
    post "/webhooks/bot_runtime/postback/#{conversation.display_id}",
         params: { content: 'ordinary', runtime_delivery_id: 'case:1' }, as: :json
    expect(response).to have_http_status(422)
    conversation.update!(assignee: human_user, label_list: %w[crcn_humano_atendendo crcn_ia_conversando pos_venda])

    if ENV['SOFIA_MONITOR_SQL']
      expect(monitor_row).to include('conflict' => true, 'owner' => 'human')
    end
    # Simulates an automation that runs after the agent opens the thread while
    # the original response is still in flight.
    automation_handler.add_label(%w[crcn_ia_conversando reserva])
    expect(conversation.reload).to be_open
    expect(conversation.label_list).to include('crcn_humano_atendendo', 'reserva')
    expect(conversation.label_list).not_to include('crcn_ia_conversando')

    incoming('Alterar para o dia 16.')
    incoming('Pode confirmar o segundo apartamento?')
    expect(conversation.reload).to be_open
    expect(conversation.assignee_id).to eq(human_user.id)
    expect(conversation.label_list).to include('crcn_humano_atendendo')

    expect(binding_record.processing_block_reason(conversation)).to be_present
    conversation.return_to_bot!

    expect(conversation.reload).to be_pending
    expect(conversation.assignee_id).to be_nil
    expect(conversation.label_list).to include('crcn_ia_conversando', 'reserva')
    expect(conversation.label_list).not_to include('crcn_humano_atendendo')
    expect(activity.map { |attrs| attrs.dig(:content_attributes, :handoff_type) }).to include('human_to_bot')
    incoming('Existe disponibilidade na nova data?')
    expect(binding_record.processing_block_reason(conversation.reload)).to be_nil
    expect(conversation.messages.outgoing).to be_empty
  end

  it 'returns a typed conflict for a late ordinary reply and acknowledges duplicate receipts once' do
    source = incoming('Primeiro pedido')
    source.update!(created_at: 2.minutes.ago)
    latest = incoming('Nova data e outro apartamento')
    path = "/webhooks/bot_runtime/postback/#{conversation.display_id}"
    payload = { content: 'synthetic', source_agent_bot_id: bot.id, runtime_delivery_id: 'first:0',
                source_message_ids: [source.id] }
    post path, params: payload, as: :json
    expect(response.parsed_body['code']).to eq('ERR_STALE_TURN')
    expect(conversation.messages.outgoing).to be_empty

    payload.merge!(source_message_ids: [latest.id], runtime_delivery_id: 'next:0')
    2.times do
      post path, params: payload, as: :json
      expect(response).to have_http_status(:ok)
    end
    expect(conversation.messages.outgoing.count).to eq(1)
    conversation.bot_handoff!
    post path, params: payload.merge(runtime_delivery_id: 'blocked:0'), as: :json
    expect(response.parsed_body['code']).to eq('ERR_STALE_TURN')
    expect(conversation.messages.outgoing.count).to eq(1)
  end

  it 'confirms a shared queue terminal reply once without assigning the supplied agent' do
    source = incoming('Preciso de atendimento humano')
    conversation.update!(status: :pending, label_list: %w[crcn_ia_conversando])
    KnowledgeRuntime::Actions.send(:execute!, conversation, { 'tool' => 'handoff', 'assignee_id' => human_user.id })
    expect(conversation.reload).to be_sofia_queue
    2.times do
      post "/webhooks/bot_runtime/postback/#{conversation.display_id}",
           params: { content: 'handoff', force: true, runtime_delivery_id: 'terminal:0',
                     source_message_ids: [source.id], source_agent_bot_id: bot.id }, as: :json
      expect(response).to have_http_status(:ok)
    end
    expect(conversation.messages.outgoing.count).to eq(1)
  end

  it 'still accepts a verified current terminal response after explicit transfer exactly once' do
    source = incoming('Preciso de atendimento humano')
    conversation.update!(assignee: human_user)
    conversation.bot_handoff!
    2.times do
      post "/webhooks/bot_runtime/postback/#{conversation.display_id}",
           params: { content: 'handoff', force: true, runtime_delivery_id: 'terminal:0',
                     source_message_ids: [source.id], source_agent_bot_id: bot.id }, as: :json
      expect(response).to have_http_status(:ok)
    end
    expect(conversation.messages.outgoing.count).to eq(1)
  end

  it 'checks whether a pending conversation with an assignee triggers the current AI label rule' do
    rule = AutomationRule.new(name: 'Synthetic AI rule', event_name: 'message_created', active: true, mode: 'simple',
                              conditions: [
                                { 'attribute_key' => 'assignee_id', 'filter_operator' => 'is_present', 'values' => [], 'query_operator' => 'AND' },
                                { 'attribute_key' => 'status', 'filter_operator' => 'equal_to', 'values' => ['pending'], 'query_operator' => 'AND' }
                              ], actions: [{ 'action_name' => 'add_label', 'action_params' => ['crcn_ia_conversando'] }])
    rule.save!(validate: false)
    conversation.update!(status: :pending, assignee: human_user)
    expect(AutomationRules::ConditionsFilterService.new(rule, conversation).perform).to be(true)
    conversation.update!(assignee: nil)
    expect(AutomationRules::ConditionsFilterService.new(rule, conversation).perform).to be(false)
  end
end
