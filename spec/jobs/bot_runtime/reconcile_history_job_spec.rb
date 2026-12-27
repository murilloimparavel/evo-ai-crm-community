# frozen_string_literal: true

require 'rails_helper'

RSpec.describe BotRuntime::ReconcileHistoryJob, type: :job do
  include ActiveSupport::Testing::TimeHelpers

  let(:agent_id) { SecureRandom.uuid }
  let(:bot) { AgentBot.create!(name: 'QA', outgoing_url: "https://example.test/api/v1/a2a/#{agent_id}") }
  let(:conversation) { create(:conversation, status: :open) }
  let(:client) { instance_double(AgentBots::SessionSyncHttpClient) }
  let(:events) { [] }

  around do |example|
    keys = %w[BOT_RUNTIME_HISTORY_BOT_ID BOT_RUNTIME_HISTORY_AGENT_ID]
    previous = keys.index_with { |key| ENV[key] }
    example.run
  ensure
    previous.each { |key, value| ENV[key] = value }
  end

  before do
    allow(BotRuntime::Config).to receive(:enabled?).and_return(true)
    allow(BotRuntime::ProcessMessageEventJob).to receive(:perform_later)
    allow(AgentBots::SessionSyncRateLimiter).to receive(:acquire_delay).and_return(0)
    allow(AgentBots::SessionSyncHttpClient).to receive(:new).and_return(client)
    allow(client).to receive(:request) do |_method, path, payload, **_opts|
      events << payload if path.end_with?('/events')
      instance_double(Net::HTTPResponse, code: '201')
    end
    expect(BotRuntime::Client).not_to receive(:new)
    AgentBotInbox.create!(inbox: conversation.inbox, agent_bot: bot, status: :active)
    conversation.inbox.reload
    ENV['BOT_RUNTIME_HISTORY_BOT_ID'] = bot.id
    ENV['BOT_RUNTIME_HISTORY_AGENT_ID'] = agent_id
  end

  def skipped(text = 'Mensagem', **attributes)
    message = create(:message, conversation: conversation, content: text)
    BotRuntime::Delivery.create!({ agent_bot: bot, message: message, message_content: text.to_s, skipped_at: Time.current,
                                   skipped_reason: 'conversation_gate:label', attempts: 1, next_attempt_at: 1.minute.ago }.merge(attributes))
  end

  it 'recovers distinct occurrences and grouped media once without copying URLs, filenames or private notes' do
    rows = [skipped('A'), skipped('A'), skipped('Áudio'), skipped('Anexos'), skipped('Sem transcrição')]
    rows[2].message.attachments.create!(file_type: :audio, meta: { transcribed_text: 'Quero reservar' })
    %i[image video file file].each do |type|
      rows[3].message.attachments.create!(file_type: type, external_url: 'https://example.test/secret', fallback_title: 'private.pdf')
    end
    rows.last.message.attachments.create!(file_type: :audio)
    skipped.message.update_column(:private, true)
    2.times { described_class.new.perform }
    expect(events.pluck(:invocation_id)).to match_array(rows.map { |row| "crm-message-#{row.message_id}" })
    expect(events.pluck(:content)).to match_array(['A', 'A', "Áudio\n[Mídia anexada: 1 áudio]\n[Transcrição automática do áudio] Quero reservar",
                                                 "Anexos\n[Mídia anexada: 1 imagem, 1 vídeo, 2 arquivos]",
                                                 "Sem transcrição\n[Mídia anexada: 1 áudio]"])
    expect(rows.map { |row| row.reload.skipped_reason }.uniq).to eq(['history_synced:conversation_gate:label'])
    expect(BotRuntime::Delivery.due).to be_empty
  end

  it 'lists quarantined deliveries by pseudonymous conversation without replaying or exposing messages' do
    first = skipped('Conteúdo privado de teste A', skipped_reason: 'turn_quarantined:legacy_pending')
    second = skipped('Conteúdo privado de teste B', skipped_reason: 'turn_quarantined:unknown_blocked')
    other_conversation = create(:conversation, status: :open)
    other_message = create(:message, conversation: other_conversation, content: 'Conteúdo privado de teste C')
    third = BotRuntime::Delivery.create!(agent_bot: bot, message: other_message, message_content: other_message.content,
                                         skipped_at: Time.current, skipped_reason: 'turn_quarantined:turn_quarantined',
                                         attempts: 9, next_attempt_at: 1.minute.ago)

    queue = BotRuntime::Delivery.review_queue
    first_ref = Digest::SHA256.hexdigest(conversation.id.to_s)[0, 24]
    other_ref = Digest::SHA256.hexdigest(other_conversation.id.to_s)[0, 24]

    expect(queue.size).to eq(3)
    expect(queue.map { |item| item[:conversation_ref] }).to contain_exactly(first_ref, first_ref, other_ref)
    expect(queue.map { |item| item[:source_ref] }).to contain_exactly(
      Digest::SHA256.hexdigest(first.message_id.to_s)[0, 24],
      Digest::SHA256.hexdigest(second.message_id.to_s)[0, 24],
      Digest::SHA256.hexdigest(third.message_id.to_s)[0, 24]
    )
    expect(queue.to_json).not_to include('Conteúdo privado de teste')
    expect(BotRuntime::Delivery.due.where(id: [first.id, second.id, third.id])).to be_empty

    described_class.new.perform

    expect(events).to be_empty
    expect([first, second, third].map { |row| row.reload.skipped_reason }).to all(start_with('turn_quarantined:'))
  end

  it 'does not replay mixed, uncertain, delivered, private, revoked, edited or old records' do
    skipped(attempts: 2)
    skipped(skipped_reason: 'runtime_outcome_unknown')
    skipped(skipped_reason: 'runtime_in_flight', skipped_at: nil)
    skipped(delivered_at: Time.current)
    skipped(skipped_at: 8.days.ago)
    skipped.message.update_column(:private, true)
    skipped.message.update_column(:content_attributes, { 'revoked_by_contact' => true })
    skipped.message.update_column(:content, 'edit')
    mixed = skipped
    BotRuntime::Delivery.create!(agent_bot: AgentBot.create!(name: 'Other'), message: mixed.message, delivered_at: Time.current)
    described_class.new.perform
    expect(events).to be_empty
  end

  it 'is disabled without both IDs and refuses a changed destination' do
    row = skipped
    ENV.delete('BOT_RUNTIME_HISTORY_AGENT_ID')
    described_class.new.perform
    expect(row.reload.skipped_reason).to eq('conversation_gate:label')
    ENV['BOT_RUNTIME_HISTORY_AGENT_ID'] = SecureRandom.uuid
    described_class.new.perform
    expect(row.reload.skipped_reason).to start_with('history_review:')
    expect(events).to be_empty
  end

  it 'keeps the original skip through a lost acknowledgement, retrying only history under the same ID' do
    row = skipped
    allow(client).to receive(:request) do |_method, _path, body, **_opts|
      events << body
      raise Net::ReadTimeout if events.one?

      instance_double(Net::HTTPResponse, code: '200')
    end
    described_class.new.perform
    expect(row.reload.skipped_at).to be_present
    expect(row.skipped_reason).to start_with('repair:')
    expect(row.last_error).to be_present
    travel 10.minutes do
      2.times { described_class.new.perform }
    end
    expect(events.size).to eq(2)
    expect(events.first).to eq(events.last)
    expect(row.reload.skipped_reason).to start_with('history_synced:')
  end

  it 'resumes an interrupted repair after its lease without reactivating the runtime' do
    row = skipped(skipped_reason: 'repair:conversation_gate:label', lease_token: SecureRandom.uuid, next_attempt_at: 4.minutes.from_now)
    described_class.new.perform
    expect(events).to be_empty
    travel 6.minutes do
      described_class.new.perform
    end
    expect(events.size).to eq(1)
    expect(row.reload.lease_token).to be_nil
    expect(row.skipped_at).to be_present
  end

  it 'defers on rate limit and moves persistent errors to review after five failed repairs' do
    row = skipped
    allow(AgentBots::SessionSyncRateLimiter).to receive(:acquire_delay).and_return(5, 0)
    expect(AgentBots::SessionSyncService).to receive(:add_event_for_message).exactly(5).times.and_return(false)
    described_class.new.perform
    expect(row.reload.attempts).to eq(1)
    expect(row.next_attempt_at).to be > Time.current
    6.times do |n|
      travel (n + 1).hours do
        described_class.new.perform
      end
    end
    expect(row.reload.skipped_reason).to start_with('history_review:')
    expect(row.skipped_at).to be_present
  end

  it 'does not let an overlapping sweep reserve the same history event' do
    row = skipped
    allow(client).to receive(:request) do |_method, _path, payload, **_opts|
      events << payload
      raise 'duplicate reservation' if events.size > 1

      described_class.new.perform
      instance_double(Net::HTTPResponse, code: '201')
    end
    described_class.new.perform
    expect(events.size).to eq(1)
    expect(row.reload.skipped_reason).to start_with('history_synced:')
  end
end
