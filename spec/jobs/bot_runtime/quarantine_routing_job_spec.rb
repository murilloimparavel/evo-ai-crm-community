# frozen_string_literal: true

require 'rails_helper'

RSpec.describe BotRuntime::QuarantineRoutingJob do
  let(:inbox) { Inbox.create!(name: 'QA', channel: Channel::WebWidget.create!(website_url: 'https://qa.example.com')) }
  let(:contact) { Contact.create!(name: 'Synthetic') }
  let(:link) { ContactInbox.create!(inbox: inbox, contact: contact, source_id: SecureRandom.hex(6)) }
  let(:conversation) { Conversation.create!(inbox: inbox, contact: contact, contact_inbox: link, status: :pending) }
  let(:bot) { AgentBot.create!(name: 'sofia_orquestradora_crcn', outgoing_url: "http://127.0.0.1:1/api/v1/a2a/#{SecureRandom.uuid}") }
  let(:redis) { Redis.new(**Redis::Config.app) }
  let(:key) { "bot_runtime:durable:v2:#{Digest::SHA256.digest(contact.id.to_s).unpack1('Q>') & 0x7FFFFFFFFFFFFFFF}:#{conversation.display_id}" }
  let(:registry) { "qa:quarantine:#{SecureRandom.hex(12)}" }

  def incoming
    Message.create!(conversation: conversation, inbox: inbox, sender: contact,
                    message_type: :incoming, content: 'Pergunta de teste')
  end

  before do
    stub_const('BotRuntime::QuarantineRoutingJob::REGISTRY', registry)
    allow(BotRuntime::Config).to receive(:enabled?).and_return(true)
    AgentBotInbox.create!(agent_bot: bot, inbox: inbox, status: :active)
    incoming # WebWidget creates its welcome templates on first contact.
    @message = incoming
    @delivery = BotRuntime::Delivery.create!(message: @message, agent_bot: bot, message_content: 'QA',
                                             delivered_at: Time.current, next_attempt_at: Time.current)
    redis.zadd(registry, Time.current.to_f * 1000, key)
  end

  after do
    redis.del(registry)
    redis.close
  end

  it 'routes an accepted but quarantined turn only once, preserving receipts and outbound count' do
    before_state = @delivery.attributes
    expect { 2.times { described_class.perform_now } }.not_to change { conversation.messages.outgoing.count }
    expect(conversation.reload).to be_sofia_queue
    expect(conversation.label_list).to include('crcn_humano_atendendo')
    expect(@delivery.reload.attributes).to eq(before_state)
    expect(redis.zcard(registry)).to eq(1)
  end

  it 'routes the latest of five incoming messages on a confirmed legacy block without replay' do
    redis.del(registry)
    4.times do |i|
      BotRuntime::Delivery.create!(message: incoming, agent_bot: bot, message_content: 'QA',
                                   next_attempt_at: 2.minutes.from_now, skipped_reason: 'turn_blocked:legacy_pending:1')
    end
    expect { described_class.perform_now }.not_to change { conversation.messages.outgoing.count }
    expect(conversation.reload).to be_sofia_queue
  end

  it 'leaves a normal live turn alone' do
    redis.del(registry)
    described_class.perform_now
    expect(conversation.reload).to be_pending
  end

  it 'preserves a human takeover and a resolved conversation' do
    agent = User.create!(name: 'QA', email: "qa-#{SecureRandom.hex(4)}@example.com")
    conversation.update!(assignee: agent)
    described_class.perform_now
    expect(conversation.reload.assignee_id).to eq(agent.id)
    conversation.update!(status: :resolved, assignee: nil)
    described_class.perform_now
    expect(conversation.reload).to be_resolved
  end

  it 'ignores a turn superseded by new input' do
    incoming
    described_class.perform_now
    expect(conversation.reload).to be_pending
  end

  it 'does not retake the conversation after a manual return' do
    described_class.perform_now
    conversation.reload.return_to_bot!
    described_class.perform_now
    expect(conversation.reload).to be_pending
  end

  it 'never queues after an outgoing reply' do
    Message.create!(conversation: conversation, inbox: inbox, sender: bot, message_type: :outgoing, content: 'Retorno')
    described_class.perform_now
    expect(conversation.reload).to be_pending
  end

  it 'clears only a proven inherited team on a quarantined reopening' do
    team = Team.create!(name: 'QA')
    conversation.update!(status: :resolved, team: team)
    reopened = incoming
    BotRuntime::Delivery.create!(message: reopened, agent_bot: bot, message_content: 'QA',
                                 next_attempt_at: 2.minutes.from_now, skipped_reason: 'turn_blocked:turn_quarantined:1')
    expect(conversation.reload.team_id).to eq(team.id)
    described_class.perform_now
    expect(conversation.reload).to be_sofia_queue
  end

  it 'does not clear a team without evidence' do
    team = Team.create!(name: 'QA')
    conversation.update!(team: team)
    described_class.perform_now
    expect(conversation.reload.team_id).to eq(team.id)
  end

  it 'preserves a human label and does not touch another bot' do
    conversation.update!(label_list: ['crcn_humano_atendendo'])
    described_class.perform_now
    expect(conversation.reload).to be_pending
    conversation.update!(label_list: [])
    bot.update!(name: 'another_bot')
    described_class.perform_now
    expect(conversation.reload).to be_pending
  end

  it 'ignores a quarantine that predates the incoming message' do
    redis.zadd(registry, 1.day.ago.to_f * 1000, key)
    described_class.perform_now
    expect(conversation.reload).to be_pending
  end

  it 'does not sweep old quarantines' do
    travel 2.hours do
      described_class.perform_now
      expect(conversation.reload).to be_pending
    end
  end
end
