# frozen_string_literal: true

require 'rails_helper'
require 'webmock/rspec'

RSpec.describe 'CRM authentication and permission filters', type: :request do
  let(:auth) { 'http://auth.test' }
  let(:user) { User.create!(name: 'Knowledge QA', email: 'knowledge-qa@example.test') }
  let(:headers) { { 'Authorization' => "Bearer #{SecureRandom.hex(16)}" } }
  let(:base) { KnowledgeBase.create!(name: 'QA', account_scope: 'community') }
  let(:path) { '/api/v1/knowledge_entries' }
  let(:json_headers) { { 'Content-Type' => 'application/json' } }

  around do |example|
    old = ENV.to_hash.slice('EVO_AUTH_SERVICE_URL', 'EVOAI_CRM_API_TOKEN')
    ENV.update('EVO_AUTH_SERVICE_URL' => auth, 'EVOAI_CRM_API_TOKEN' => 'qa-service')
    example.run
  ensure
    %w[EVO_AUTH_SERVICE_URL EVOAI_CRM_API_TOKEN].each { |key| ENV[key] = old[key] }
    Current.reset
  end

  def authenticate(role, permissions)
    actor = { id: user.id, email: user.email, role: { key: role } }
    stub_request(:post, "#{auth}/api/v1/auth/validate")
      .with(headers: headers)
      .to_return(status: 200, headers: json_headers, body: { success: true, data: { user: actor } }.to_json)
    stub_request(:post, "#{auth}/api/v1/users/#{user.id}/check_permission")
      .with(headers: { 'X-Service-Token' => 'qa-service' }).to_return do |request|
        granted = permissions.include?(JSON.parse(request.body).fetch('permission_key'))
        { status: 200, headers: json_headers, body: { success: true, data: { has_permission: granted } }.to_json }
      end
  end

  it 'creates a draft, publishes it in a second base and archives it as administrator' do
    KnowledgeBase.create!(name: 'Default', account_scope: 'community', legacy_default: true)
    authenticate('administrator', %w[ai_knowledge.create ai_knowledge.publish ai_knowledge.read])
    attrs = { title: 'QA', content_type: 'rule', body: 'Synthetic', knowledge_base_id: base.id }
    post path, params: { ai_knowledge_entry: attrs }, headers: headers, as: :json
    expect(response).to have_http_status(:created)
    entry = KnowledgeEntry.find(response.parsed_body.dig('data', 'id'))
    expect(entry).to have_attributes(status: 'draft', knowledge_base_id: base.id, created_by_id: user.id)
    post "#{path}/#{entry.id}/publish", headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(entry.reload.status).to eq('published')
    get "#{path}/#{entry.id}", headers: headers, as: :json
    expect(response.parsed_body.dig('data', 'status')).to eq('published')
    post "#{path}/#{entry.id}/archive", headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(entry.reload.status).to eq('archived')
  end

  it 'keeps a draft private when a reader tries to publish' do
    authenticate('agent', %w[ai_knowledge.read])
    entry = KnowledgeEntry.create!(account_scope: 'community', knowledge_base: base, title: 'QA', body: 'Synthetic', content_type: 'rule')
    post "#{path}/#{entry.id}/publish", headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(entry.reload.status).to eq('draft')
  end

  it 'returns the authenticated customer dashboard with only supported filters' do
    authenticate('super_admin', %w[dashboard.read])
    inbox = Inbox.create!(name: 'Dashboard QA', channel: Channel::WebWidget.create!(website_url: 'https://dashboard.example.test'))
    filters = { inbox_id: inbox.id, since: '2026-01-01', until: '2026-01-03', untrusted: 'ignore' }
    get '/api/v1/dashboard/customer', params: filters, headers: headers
    expect(response).to have_http_status(:ok)
    data = response.parsed_body.fetch('data')
    expect(data.fetch('filters')).to eq('inbox_id' => inbox.id.to_s)
    expect(data.dig('period', 'days')).to eq(3)
    expect(data.dig('stats', 'total_conversations')).to eq(0)
  end

  it 'rejects a missing credential' do
    get path, as: :json
    expect(response).to have_http_status(:unauthorized)
  end
end
