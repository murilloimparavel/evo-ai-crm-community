# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Verified service handoff', type: :request do
  let(:inbox) { Inbox.create!(name: 'QA', channel: Channel::WebWidget.create!(website_url: 'https://qa.example.com')) }
  let(:contact) { Contact.create!(name: 'Synthetic') }
  let(:link) { ContactInbox.create!(inbox: inbox, contact: contact, source_id: SecureRandom.hex(6)) }
  let(:conversation) { Conversation.create!(inbox: inbox, contact: contact, contact_inbox: link) }
  let(:agent) { User.create!(name: 'QA', email: "qa-#{SecureRandom.hex(4)}@example.com") }
  let(:secret) { SecureRandom.hex(32) }
  let(:headers) { { 'X-Service-Token' => secret } }

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('EVOAI_CRM_API_TOKEN').and_return(secret)
    conversation.update!(status: :pending, label_list: %w[crcn_ia_conversando])
  end

  def handoff(target)
    post "/api/v1/conversations/#{conversation.display_id}/toggle_status",
         params: { status: 'open', bot_handoff: true }.merge(target), headers: headers, as: :json
  end

  it 'rejects a stale contact binding without opening a queue or changing ownership' do
    handoff(queue_only: true, expected_contact_id: SecureRandom.uuid)
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to be_pending
    expect(conversation.additional_attributes).not_to have_key('sofia_queue_since')
    expect(conversation.messages.outgoing).to be_empty
  end

  context 'late historical messages' do
    let(:bot) { AgentBot.create!(name: 'sofia_orquestradora_crcn', outgoing_url: "http://127.0.0.1:1/api/v1/a2a/#{SecureRandom.uuid}") }

    before do
      AgentBotInbox.create!(agent_bot: bot, inbox: inbox, status: :active)
      conversation.update!(status: :resolved)
      ReportingEvent.create!(conversation: conversation, name: 'conversation_resolved', value: 1, event_end_time: 2.days.ago)
    end

    it 'retains old messages without reopening or journaling and allows a new turn' do
      old = Message.create!(conversation: conversation, inbox: inbox, sender: contact, message_type: :incoming,
                            content: 'old', created_at: 6.days.ago)
      expect(old.reload).to be_imported
      expect(conversation.reload).to be_resolved
      expect(BotRuntime::MessageEvent.exists?(message_id: old.id)).to be(false)
      fresh = Message.create!(conversation: conversation, inbox: inbox, sender: contact, message_type: :incoming, content: 'fresh')
      expect(fresh.reload).to be_live
      expect(conversation.reload).to be_pending
    end
  end

  context 'reopened queue with no IA tag' do
    let(:team) { Team.create!(name: 'Old support') }
    let(:bot) { AgentBot.create!(name: 'sofia_orquestradora_crcn', outgoing_url: "http://127.0.0.1:1/api/v1/a2a/#{SecureRandom.uuid}") }

    before do
      AgentBotInbox.create!(agent_bot: bot, inbox: inbox, status: :active)
      conversation.update!(status: :resolved, team: team, label_list: [])
      Message.create!(conversation: conversation, inbox: inbox, sender: contact, message_type: :incoming, content: 'QA')
      expect(conversation.reload).to have_attributes(status: 'pending', team_id: team.id)
    end

    it 'accepts a verified previous team without assigning or sending twice' do
      expect do
        2.times do
          handoff(queue_only: true)
          expect(response).to have_http_status(:ok)
        end
      end.not_to change { conversation.messages.outgoing.count }
      expect(conversation.reload).to be_sofia_queue
    end

    it 'does not release a new team' do
      replacement = Team.create!(name: 'New support')
      conversation.update!(team: replacement)
      handoff(queue_only: true)
      expect(response).to have_http_status(:conflict)
      expect(conversation.reload.team_id).to eq(replacement.id)
      review = conversation.additional_attributes.fetch('sofia_queue_review_since')
      handoff(queue_only: true)
      expect(conversation.reload.additional_attributes['sofia_queue_review_since']).to eq(review)
      conversation.update!(status: :resolved)
      expect(conversation.reload.additional_attributes).not_to have_key('sofia_queue_review_since')
    end

    it 'does not release after a human message' do
      Message.create!(conversation: conversation, inbox: inbox, sender: agent, message_type: :outgoing, content: 'QA')
      handoff(queue_only: true)
      expect(response).to have_http_status(:conflict)
      expect(conversation.reload.team_id).to eq(team.id)
    end

    it 'does not release a human marker' do
      conversation.update!(label_list: ['crcn_humano_atendendo'])
      handoff(queue_only: true)
      expect(response).to have_http_status(:conflict)
      expect(conversation.reload.team_id).to eq(team.id)
    end
  end

  it 'rejects an unassigned request and a stale destination' do
    handoff({})
    expect(response).to have_http_status(:conflict)
    handoff(assignee_id: agent.id)
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to be_pending
  end

  it 'opens the unassigned human queue and replaces the bot marker' do
    post "/api/v1/conversations/#{conversation.display_id}/toggle_status",
         params: { status: 'open', bot_handoff: true, queue_only: true }, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('data')).to include(
      'status' => 'open', 'assignee_id' => nil, 'team_id' => nil
    )
    expect(conversation.reload).to have_attributes(status: 'open', assignee_id: nil, team_id: nil)
    expect(conversation.label_list).to contain_exactly('crcn_humano_atendendo')
  end

  it 'leaves the queue only when claimed and refuses a late transfer' do
    inbox.members << agent
    base = "/api/v1/conversations/#{conversation.display_id}"
    payload = { status: 'open', bot_handoff: true, queue_only: true }
    post "#{base}/toggle_status", params: payload, headers: headers, as: :json
    expect(Conversation.open.unassigned.exists?(id: conversation.id)).to be(true)
    post "#{base}/assignments/claim", params: { assignee_id: agent.id }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(Conversation.open.unassigned.exists?(id: conversation.id)).to be(false)
    post "#{base}/toggle_status", params: payload, headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload.assignee_id).to eq(agent.id)
    expect(conversation.additional_attributes).not_to have_key('sofia_queue_since')
  end

  it 'accepts a repeated queue handoff without changing its unassigned state' do
    path = "/api/v1/conversations/#{conversation.display_id}/toggle_status"
    payload = { status: 'open', bot_handoff: true, queue_only: true }

    2.times { post path, params: payload, headers: headers, as: :json }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('data')).to include(
      'status' => 'open', 'assignee_id' => nil, 'team_id' => nil
    )
    expect(conversation.reload.label_list).to contain_exactly('crcn_humano_atendendo')
  end

  it 'preserves an owner that exists when the queue handoff obtains the lock' do
    conversation.update!(assignee: agent)
    post "/api/v1/conversations/#{conversation.display_id}/toggle_status",
         params: { status: 'open', bot_handoff: true, queue_only: true }, headers: headers, as: :json

    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to have_attributes(status: 'pending', assignee_id: agent.id)
  end

  it 'confirms the assignment and opening through both service endpoints' do
    post "/api/v1/conversations/#{conversation.display_id}/assignments",
         params: { assignee_id: agent.id, bot_handoff: true }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    handoff(assignee_id: agent.id)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('data')).to include('status' => 'open', 'assignee_id' => agent.id)
    expect(conversation.reload.label_list).to match_array(%w[crcn_humano_atendendo])
  end

  it 'blocks orphaned legacy service toggles but accepts an existing assignment' do
    AgentBotInbox.create!(inbox: inbox, agent_bot: AgentBot.create!(name: 'Synthetic'))
    path = "/api/v1/conversations/#{conversation.display_id}/toggle_status"
    post path, params: { status: 'open' }, headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to be_pending
    conversation.update!(assignee: agent)
    post path, params: { status: 'open' }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(conversation.reload).to be_open
  end

  it 'preserves a human who claimed the conversation before the assignment' do
    conversation.update!(assignee: agent, status: :open)
    post "/api/v1/conversations/#{conversation.id}/assignments",
         params: { assignee_id: SecureRandom.uuid, bot_handoff: true }, headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload.assignee_id).to eq(agent.id)
  end

  it 'confirms a team destination without requiring a named user' do
    team = Team.create!(name: 'Synthetic support')
    post "/api/v1/conversations/#{conversation.id}/assignments",
         params: { team_id: team.id, bot_handoff: true }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    post "/api/v1/conversations/#{conversation.id}/assignments",
         params: { team_id: team.id, bot_handoff: true }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    handoff(team_id: team.id)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('data')).to include('team_id' => team.id, 'status' => 'open')
    expect(conversation.reload).to have_attributes(assignee_id: nil, team_id: team.id)
  end

  it 'rejects an invalid team without changing an existing owner or status' do
    conversation.update!(team: Team.create!(name: 'Existing support'))
    missing_team_id = SecureRandom.uuid

    post "/api/v1/conversations/#{conversation.id}/assignments",
         params: { team_id: missing_team_id, bot_handoff: true }, headers: headers, as: :json

    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to have_attributes(status: 'pending', assignee_id: nil)
    expect(conversation.team_id).not_to eq(missing_team_id)
  end

  it 'opens a reachable team atomically even if the confirmation call never arrives' do
    team = Team.create!(name: 'Post-sales', allow_auto_assign: false)
    team.members << agent
    path = "/api/v1/conversations/#{conversation.id}/assignments"
    payload = { team_id: team.id, bot_handoff: true, open_on_assignment: true }
    post path, params: payload, headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to have_attributes(status: 'pending', team_id: nil)
    inbox.members << agent
    post path, params: payload, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(conversation.reload).to have_attributes(status: 'open', team_id: team.id)
    expect(conversation.label_list).to contain_exactly('crcn_humano_atendendo')
    expect { post path, params: payload, headers: headers, as: :json }.not_to change { conversation.messages.count }
    expect(response).to have_http_status(:ok)
  end

  it 'rolls the assignment back if opening fails inside the lock' do
    inbox.members << agent
    allow_any_instance_of(Conversation).to receive(:bot_handoff!).and_raise(ActiveRecord::Rollback)
    post "/api/v1/conversations/#{conversation.id}/assignments",
         params: { assignee_id: agent.id, bot_handoff: true, open_on_assignment: true }, headers: headers, as: :json
    expect(conversation.reload).to have_attributes(status: 'pending', assignee_id: nil)
  end

  it 'does not replace an existing team with a generated assignee' do
    inbox.members << agent
    team = Team.create!(name: 'Original team')
    conversation.update!(team: team)
    post "/api/v1/conversations/#{conversation.id}/assignments",
         params: { assignee_id: agent.id, bot_handoff: true, open_on_assignment: true }, headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to have_attributes(team_id: team.id, assignee_id: nil)
  end

  it 'never reopens a resolved conversation for a late transfer' do
    conversation.update!(status: :resolved, assignee: agent)
    handoff(assignee_id: agent.id)
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to be_resolved
  end
  describe 'automatic recovery' do
    let(:bot) { AgentBot.create!(name: 'sofia_orquestradora_crcn', outgoing_url: "http://127.0.0.1:1/api/v1/a2a/#{SecureRandom.uuid}") }
    let(:source) { Message.create!(conversation: conversation, inbox: inbox, sender: contact, message_type: :incoming, content: 'humano') }
    let(:args) { [conversation.id, contact.id, bot.id, source.id.to_s] }

    before do
      AgentBotInbox.create!(agent_bot: bot, inbox: inbox, status: :active)
      source
    end

    it 'queues once without dispatching customer messages' do
      expect { 2.times { AgentBots::SofiaQueueRecoveryJob.perform_now(*args) } }
        .not_to change { conversation.messages.outgoing.count }
      expect(conversation.reload).to be_sofia_queue
    end

    it 'schedules the durable runtime receipt once under the delivery lock' do
      controller = Webhooks::BotRuntimeController.new
      controller.params = ActionController::Parameters.new(
        runtime_delivery_id: 'test:0', source_message_ids: [source.id.to_s], source_agent_bot_id: bot.id,
        sofia_queue_recovery: true
      )
      job = double
      expect(AgentBots::SofiaQueueRecoveryJob).to receive(:set).once.and_return(job)
      expect(job).to receive(:perform_later).with(*args)
      2.times { controller.send(:create_runtime_reply, bot, conversation, 'synthetic') }
    end

    it 'preserves human ownership and a later refusal' do
      conversation.update!(assignee: agent)
      AgentBots::SofiaQueueRecoveryJob.perform_now(*args)
      expect(conversation.reload.assignee_id).to eq(agent.id)
    end

    it 'requires a real artifact rather than a text claim' do
      processor = AgentBots::ResponseProcessor.new(bot, { event: 'message_created', id: source.id })
      job = double
      expect(AgentBots::SofiaQueueRecoveryJob).to receive(:set).once.and_return(job)
      expect(job).to receive(:perform_later).with(*args)
      %w[text data].each do |type|
        parts = [{ 'type' => type, 'data' => { 'sofia_queue_recovery' => true } }]
        processor.send(:schedule_queue_recovery, [{ 'parts' => parts }], conversation)
      end
    end

    it 'abandons superseded requests and closed conversations' do
      Message.create!(conversation: conversation, inbox: inbox, sender: contact, message_type: :incoming, content: 'desisti')
      AgentBots::SofiaQueueRecoveryJob.perform_now(*args)
      expect(conversation.reload).to be_pending
      conversation.update!(status: :resolved)
      AgentBots::SofiaQueueRecoveryJob.perform_now(*args)
      expect(conversation.reload).to be_resolved
    end
  end
end
