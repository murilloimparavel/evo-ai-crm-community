# frozen_string_literal: true

require 'rails_helper'

RSpec.describe BotRuntime::DeliverPendingEventJob, type: :job do
  subject(:job) { described_class.new }

  let(:delivery_state) do
    { delivered_at: nil, skipped_at: nil, skipped_reason: nil, lease_token: 'lease-1', attempts: 0,
      next_attempt_at: 1.minute.ago, last_error: nil }
  end

  let(:delivery) do
    instance_double(BotRuntime::Delivery, id: 'delivery-1', delivered_at: nil,
                                          next_attempt_at: 1.minute.ago, attempts: 0, skipped_reason: nil,
                                          last_error: nil, message_id: 'message-1',
                                          agent_bot_id: 'bot-1', message_content: '20/11 a 23/11', message: message,
                                          agent_bot: bot, lease_token: 'lease-1', skipped_at: nil)
  end
  let(:message) { instance_double(Message, live?: true, sender_type: 'Contact', conversation: conversation, incoming?: true, private?: false, content_attributes: {}) }
  let(:conversation) { instance_double(Conversation, pending?: false, inbox: inbox, post_conversation?: false) }
  let(:inbox) { instance_double(Inbox, agent_bot_inbox: assignment) }
  let(:assignment) { instance_double(AgentBotInbox, active?: true, agent_bot_id: 'bot-1', processing_block_reason: nil) }
  let(:bot) { instance_double(AgentBot) }
  let(:builder) { instance_double(BotRuntime::DelegationService, build_message_event: { message_content: 'changed' }) }
  let(:client) { instance_double(BotRuntime::Client) }
  let(:result) do
    BotRuntime::TranscriptionEnricher::Result.new(event: { message_content: '20/11 a 23/11' },
                                                  fallback_reasons: [], in_progress: false, forward_to_agent: true)
  end

  before do
    allow(AgentBots::SessionSyncRateLimiter).to receive(:acquire_delay).and_return(0)
    allow(SecureRandom).to receive(:uuid).and_return('lease-1')
    allow(BotRuntime::Config).to receive(:enabled?).and_return(true)
    allow(BotRuntime::Delivery).to receive(:find_by).with(id: 'delivery-1').and_return(delivery)
    allow(delivery).to receive(:with_lock).and_yield
    allow(delivery).to receive(:update!) { |attributes| delivery_state.merge!(attributes) }
    %i[delivered_at skipped_at skipped_reason lease_token attempts next_attempt_at last_error].each do |attribute|
      allow(delivery).to receive(attribute) { delivery_state[attribute] }
    end
    allow(BotRuntime::DelegationService).to receive(:new).with(bot, message, conversation).and_return(builder)
    allow(BotRuntime::TranscriptionEnricher).to receive(:enrich)
      .with({ message_content: '20/11 a 23/11' }, in_progress_fallback: false).and_return(result)
    allow(BotRuntime::Client).to receive(:new).and_return(client)
  end

  it 'reconstructs the event while preserving the original text and acknowledges only successful delivery' do
    expect(client).to receive(:send_event).with(result.event)
    expect(delivery).to receive(:update!).with(hash_including(delivered_at: anything, last_error: nil, lease_token: nil))
    job.perform('delivery-1')
  end

  it 'keeps a failed request pending for scheduled replay, including circuit-open failures' do
    allow(client).to receive(:send_event).and_raise(BotRuntime::CircuitBreaker::CircuitOpenError)
    expect(delivery).not_to receive(:update!).with(hash_including(:delivered_at))
    expect(delivery).to receive(:update!).with(hash_including(next_attempt_at: anything,
                                                               last_error: 'BotRuntime::CircuitBreaker::CircuitOpenError',
                                                               lease_token: nil))
    job.perform('delivery-1')
  end

  it 'does not send an already acknowledged delivery again' do
    allow(delivery).to receive(:delivered_at).and_return(Time.current)
    expect(client).not_to receive(:send_event)
    job.perform('delivery-1')
  end

  it 'does not let a delayed replay bypass the delivery next-attempt time' do
    allow(delivery).to receive(:next_attempt_at).and_return(5.minutes.from_now)
    expect(client).not_to receive(:send_event)
    expect(delivery).not_to receive(:update!)
    job.perform('delivery-1')
  end

  it 'keeps audio contention pending without acknowledging it' do
    result.in_progress = true
    scheduled = instance_double(ActiveJob::ConfiguredJob, perform_later: nil)
    allow(described_class).to receive(:set).with(wait: 5.seconds).and_return(scheduled)
    expect(client).not_to receive(:send_event)
    expect(delivery).not_to receive(:update!).with(hash_including(:delivered_at))
    job.perform('delivery-1')
  end

  it 'retains audio fallback failures for retry' do
    result.forward_to_agent = false
    result.fallback_reasons = [:unavailable]
    allow(BotRuntime::AudioFallbackService).to receive(:deliver).and_return(false)
    expect(delivery).not_to receive(:update!).with(hash_including(:delivered_at))
    expect(delivery).to receive(:update!).with(hash_including(next_attempt_at: anything, last_error: 'RuntimeError',
                                                               lease_token: nil))
    job.perform('delivery-1')
  end

  it 'does not acknowledge an expired attempt after another worker took its lease' do
    allow(delivery).to receive(:lease_token).and_return('newer-lease')
    allow(client).to receive(:send_event)
    expect(delivery).not_to receive(:update!).with(hash_including(:delivered_at))
    job.perform('delivery-1')
  end

  it 'records a terminal skip when conversation eligibility changes during an outage' do
    allow(assignment).to receive(:agent_bot_id).and_return('another-bot')
    expect(client).not_to receive(:send_event)
    expect(delivery).to receive(:update!).with(hash_including(skipped_at: anything,
                                                               skipped_reason: 'bot_assignment_changed', lease_token: nil))
    job.perform('delivery-1')
  end

  %w[status_open label repetition].each do |gate_reason|
    it "synchronously syncs a public incoming message blocked by the #{gate_reason} gate" do
      allow(assignment).to receive(:processing_block_reason).with(conversation).and_return(gate_reason)
      expect(AgentBots::SessionSyncService).to receive(:add_event_for_message).with(message).and_return(true)
      expect(client).not_to receive(:send_event)
      expect(delivery).to receive(:update!).with(hash_including(skipped_at: anything,
                                                                 skipped_reason: "history_synced:conversation_gate:#{gate_reason}",
                                                                 last_error: nil, lease_token: nil))

      job.perform('delivery-1')
    end
  end

  [false, nil].each do |sync_result|
    it "keeps a gated message pending when session sync returns #{sync_result.inspect}" do
      allow(assignment).to receive(:processing_block_reason).with(conversation).and_return('status_open')
      allow(AgentBots::SessionSyncService).to receive(:add_event_for_message).with(message).and_return(sync_result)
      expect(client).not_to receive(:send_event)
      expect(delivery).not_to receive(:update!).with(hash_including(:delivered_at))
      expect(delivery).to receive(:update!).with(hash_including(next_attempt_at: anything,
                                                                 last_error: 'RuntimeError', lease_token: nil))

      job.perform('delivery-1')
    end
  end

  it 'retries a failed gate sync without sending the event after the label is removed' do
    allow(assignment).to receive(:processing_block_reason).with(conversation).and_return('label', nil)
    expect(AgentBots::SessionSyncService).to receive(:add_event_for_message).with(message).twice.and_return(false, true)
    expect(client).not_to receive(:send_event)
    expect(delivery).to receive(:update!).with(hash_including(skipped_reason: 'conversation_gate:label'))
    expect(delivery).to receive(:update!).with(hash_including(next_attempt_at: anything,
                                                               last_error: 'RuntimeError', lease_token: nil))
    expect(delivery).to receive(:update!).with(hash_including(skipped_at: anything,
                                                               skipped_reason: 'history_synced:conversation_gate:label',
                                                               last_error: nil, lease_token: nil))

    job.perform('delivery-1')
    travel 1.minute do
      job.perform('delivery-1')
    end
  end

  it 'marks a gate as outcome unknown when a previous runtime attempt may have reached the bot' do
    delivery_state[:skipped_reason] = 'runtime_in_flight'
    allow(assignment).to receive(:processing_block_reason).with(conversation).and_return('label')
    expect(AgentBots::SessionSyncService).not_to receive(:add_event_for_message)
    expect(client).not_to receive(:send_event)
    expect(delivery).to receive(:update!).with(hash_including(skipped_at: anything,
                                                               skipped_reason: 'runtime_outcome_unknown', lease_token: nil))

    job.perform('delivery-1')
  end

  it 'does not sync a private message blocked by a conversation gate' do
    allow(message).to receive(:private?).and_return(true)
    allow(assignment).to receive(:processing_block_reason).with(conversation).and_return('label')
    expect(AgentBots::SessionSyncService).not_to receive(:add_event_for_message)
    expect(delivery).to receive(:update!).with(hash_including(skipped_at: anything,
                                                               skipped_reason: 'private_message', lease_token: nil))

    job.perform('delivery-1')
  end

  it 'does not compensate an outgoing message on the incoming path' do
    allow(message).to receive(:incoming?).and_return(false)
    expect(AgentBots::SessionSyncService).not_to receive(:add_event_for_message)
    expect(client).not_to receive(:send_event)
    job.perform('delivery-1')
    expect(delivery_state[:skipped_reason]).to eq('not_incoming')
  end

  it 'can sync after an open circuit prevented the original POST' do
    allow(client).to receive(:send_event).and_raise(BotRuntime::CircuitBreaker::CircuitOpenError)
    job.perform('delivery-1')
    expect(delivery_state[:skipped_reason]).to be_nil
    allow(assignment).to receive(:processing_block_reason).and_return('label')
    expect(AgentBots::SessionSyncService).to receive(:add_event_for_message).with(message).and_return(true)
    travel 1.minute do
      job.perform('delivery-1')
    end
    expect(delivery_state[:skipped_reason]).to eq('history_synced:conversation_gate:label')
  end

  it 'quarantines after five blocked turns, logs sanitized review once, and keeps delivery unacknowledged' do
    allow(client).to receive(:send_event).and_raise(BotRuntime::Client::TurnBlockedError.new('blocked', 'legacy_pending'))
    allow(BotRuntime::TranscriptionEnricher).to receive(:enrich).and_return(result)
    logs = []
    allow(Rails.logger).to receive(:warn) { |line| logs << JSON.parse(line) }

    delivery_state[:attempts] = 120
    5.times do
      job.perform('delivery-1')
      delivery_state[:next_attempt_at] = 1.minute.ago
      delivery_state[:lease_token] = 'lease-1'
    end

    expect(delivery_state[:delivered_at]).to be_nil
    expect(delivery_state[:skipped_at]).to be_present
    expect(delivery_state[:skipped_reason]).to eq('turn_quarantined:legacy_pending')
    expect(delivery_state[:last_error]).to eq('ERR_TURN_BLOCKED:legacy_pending:5')
    expect(logs.map { |log| log['phase'] }).to eq(%w[blocked review])
    expect(logs.last).to include('event' => 'sofia.crm', 'status' => 409, 'reason' => 'legacy_pending',
                                 'source_ref' => Digest::SHA256.hexdigest('message-1')[0, 24], 'attempt' => 125)
  end

  it 'does not emit a block log when its lease expired before finalization' do
    allow(client).to receive(:send_event).and_raise(BotRuntime::Client::TurnBlockedError.new('blocked'))
    allow(delivery).to receive(:lease_token).and_return('newer-lease')
    expect(Rails.logger).not_to receive(:warn)
    job.perform('delivery-1')
  end
  describe 'resolution evidence' do
    it 'uses only a newer live customer input on a pending conversation' do
      allow(assignment).to receive(:agent_bot).and_return(bot)
      allow(bot).to receive(:name).and_return('sofia_orquestradora_crcn')
      resolved = Time.at(1_800_000_000)
      events = double('reporting events')
      allow(conversation).to receive_messages(pending?: true, reporting_events: events)
      allow(events).to receive(:where).with(name: 'conversation_resolved').and_return(events)
      allow(events).to receive(:maximum).with(:event_end_time).and_return(resolved)
      allow(message).to receive(:created_at).and_return(resolved + 2)
      boundary = { resolved_ms: 1_800_000_000_000, received_ms: 1_800_000_002_000 }
      expect(client).to receive(:send_event).once.with(result.event.merge(resolution: boundary))
      job.perform('delivery-1')
      allow(events).to receive(:maximum).with(:event_end_time).and_return(nil)
      expect(job.send(:resolution_boundary, message)).to eq(resolved_ms: 0, received_ms: boundary[:received_ms])
      allow(bot).to receive(:name).and_return('other')
      expect(job.send(:resolution_boundary, message)).to be_nil
      allow(bot).to receive(:name).and_return('sofia_orquestradora_crcn')
      allow(events).to receive(:maximum).with(:event_end_time).and_return(resolved)
      allow(message).to receive(:created_at).and_return(resolved)
      expect(job.send(:resolution_boundary, message)).to be_nil
      expect(job.send(:eligibility_block_reason, delivery, message)).to eq('before_last_resolution')
      allow(message).to receive_messages(created_at: resolved + 2, live?: false)
      expect(job.send(:resolution_boundary, message)).to be_nil
    end
  end
end
