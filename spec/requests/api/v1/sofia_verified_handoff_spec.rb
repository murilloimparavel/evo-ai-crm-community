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

  it 'rejects an unassigned request and a stale destination' do
    handoff({})
    expect(response).to have_http_status(:conflict)
    handoff(assignee_id: agent.id)
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to be_pending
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
    handoff(team_id: team.id)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('data')).to include('team_id' => team.id, 'status' => 'open')
  end

  it 'never reopens a resolved conversation for a late transfer' do
    conversation.update!(status: :resolved, assignee: agent)
    handoff(assignee_id: agent.id)
    expect(response).to have_http_status(:conflict)
    expect(conversation.reload).to be_resolved
  end
end
