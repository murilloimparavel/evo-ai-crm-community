# frozen_string_literal: true

require 'rails_helper'
require 'webmock/rspec'
require Rails.root.join('spec/support/evo_core_api_keys_table')

RSpec.describe 'Knowledge graph provider selection through indexing', type: :request do
  let(:base) { KnowledgeBase.create!(account_scope: 'community', name: 'Atendimento') }
  let(:agent_id) { SecureRandom.uuid }
  let(:user) { User.create!(name: 'Operador', email: "graph-#{SecureRandom.hex(4)}@example.test") }
  let(:model_id) { 'openrouter/auto' }
  let(:api_key) { "synthetic-#{SecureRandom.hex(16)}" }
  let(:bearer) { 'Bearer synthetic-user-session' }
  let(:source) { 'Mount Elbert is located in Colorado.' }

  # The shared Core table is created outside transactional examples.
  # rubocop:disable RSpec/BeforeAfterAll
  before(:all) { EvoCoreApiKeysTable.create! }
  after(:all) { EvoCoreApiKeysTable.drop! }
  # rubocop:enable RSpec/BeforeAfterAll

  around do |example|
    ClimateControl.modify(
      'EVO_AI_ENCRYPTION_KEY' => Base64.urlsafe_encode64(SecureRandom.random_bytes(32)),
      'KNOWLEDGE_RUNTIME_ACCOUNT_MODE' => 'community-single', 'KNOWLEDGE_RUNTIME_ACCOUNT_SCOPE' => 'community',
      'KNOWLEDGE_GRAPH_ETL_ENABLED' => 'true', 'KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED' => 'true'
    ) { example.run }
  end

  before do
    actor = user
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) { Current.user = actor } # rubocop:disable RSpec/AnyInstance
    allow_any_instance_of(Api::BaseController).to receive(:has_user_permission?).and_return(true) # rubocop:disable RSpec/AnyInstance
  end

  after { Current.reset }

  # This example checks the selected credential through the complete request and job lifecycle.
  # rubocop:disable RSpec/ExampleLength, RSpec/MultipleExpectations, Rails/SkipsModelValidations
  it 'persists the catalogue choice, decrypts the same registered credential for the worker and answers without another completion' do
    id = SecureRandom.uuid
    Ai::Credential.insert_all!([{ id: id, name: "Synthetic #{id}", provider: 'openrouter', key: Ai::CredentialEncryptor.encrypt(api_key),
                                  scope: 'account', is_active: true, created_at: Time.current, updated_at: Time.current }])
    catalog = stub_request(:get, %r{/api/v1/agents/apikeys/#{id}/models$}).with(headers: { 'Authorization' => bearer }).to_return_json(
      body: { success: true, data: { provider: 'openrouter', supported: true,
                                     models: [{ value: "openrouter/#{model_id}", label: 'Auto', provider: 'openrouter' }] } }
    )
    patch "/api/v1/knowledge_bases/#{base.id}/etl_settings",
          params: { provider: 'openrouter', model: model_id, lock_version: base.lock_version },
          headers: { 'Authorization' => bearer }, as: :json
    expect(response).to have_http_status(:ok)
    expect(catalog).to have_been_requested.once
    expect(base.reload.knowledge_graph_model).to eq(model_id)
    expect(response.body).not_to include(api_key)

    KnowledgeAgentBinding.create!(account_scope: 'community', knowledge_base: base, external_agent_id: agent_id, enabled: true)
    content = { triples: [{ subject: 'Mount Elbert', predicate: 'located_in', object: 'Colorado', evidence: source }] }.to_json
    completion = stub_request(:post, 'https://openrouter.ai/api/v1/chat/completions')
                 .with(headers: { 'Authorization' => "Bearer #{api_key}" }, body: hash_including(model: model_id))
                 .to_return_json(body: { choices: [{ message: { content: content } }] })
    entry = KnowledgeEntry.create!(knowledge_base: base, account_scope: 'community', title: 'Mountain reference',
                                   body: source, content_type: 'company', status: 'published')
    expect(Knowledge::GraphIndexJob.perform_now(entry.id)).to eq(:indexed)
    2.times do
      answer = KnowledgeRuntime::Retrieval.call(account_scope: 'community', agent_id: agent_id, query: 'Is Mount Elbert located in Oregon?')
      expect(answer.first.fetch(:graph_paths)).to include(a_hash_including(object: 'Colorado'))
    end
    patch "/api/v1/knowledge_bases/#{base.id}/etl_settings",
          params: { provider: nil, model: nil, lock_version: base.reload.lock_version },
          headers: { 'Authorization' => bearer }, as: :json
    expect(response).to have_http_status(:ok)
    expect(base.reload.knowledge_graph_provider).to be_nil
    expect(base.knowledge_graph_model).to be_nil
    expect(KnowledgeRuntime::Retrieval.call(account_scope: 'community', agent_id: agent_id, query: 'Is Mount Elbert located in Oregon?')).to be_empty
    expect(catalog).to have_been_requested.once
    expect(completion).to have_been_requested.once
  end
  # rubocop:enable RSpec/ExampleLength, RSpec/MultipleExpectations, Rails/SkipsModelValidations
end
