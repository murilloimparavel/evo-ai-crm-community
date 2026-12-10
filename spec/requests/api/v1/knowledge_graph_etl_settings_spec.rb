require 'rails_helper'

RSpec.describe 'Knowledge graph ETL settings API', type: :request do
  let(:user) { User.create!(name: 'Operator', email: "graph-settings-#{SecureRandom.hex(5)}@example.test") }
  let(:base) { KnowledgeBase.create!(account_scope: 'community', name: 'ETL settings') }
  let(:credential) { double(id: 'credential-1', provider: 'openai', base_url: nil) } # rubocop:disable RSpec/VerifiedDoubles
  let(:catalog) do
    [{ 'value' => 'openai/gpt-4.1-mini', 'label' => 'GPT 4.1 mini' },
     { 'value' => 'openai/gpt-4.1-nano', 'label' => 'GPT 4.1 nano' }]
  end

  before do
    actor = user
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) { Current.user = actor } # rubocop:disable RSpec/AnyInstance
    allow_any_instance_of(Api::BaseController).to receive(:has_user_permission?).and_return(true) # rubocop:disable RSpec/AnyInstance
    allow(Knowledge::GraphExtractor).to receive(:inherited_profile).and_return(provider: 'openai', model: 'gpt-4.1-nano')
    allow(Ai::CredentialResolver).to receive(:resolve) do |for_consumer:, account:, provider:|
      credential if for_consumer == :knowledge_graph_etl && account == 'community' && provider == 'openai'
    end
    allow(EvoAiCoreService).to receive(:list_api_key_models).with('credential-1', anything).and_return(catalog)
  end

  after { Current.reset }

  it 'returns only the effective provider catalog metadata and never credential secrets' do
    get "/api/v1/knowledge_bases/#{base.id}/etl_settings"

    expect(response).to have_http_status(:ok)
    data = response.parsed_body.fetch('data')
    expect(data.slice('provider', 'model', 'inherited')).to eq(
      'provider' => nil, 'model' => nil, 'inherited' => { 'provider' => 'openai', 'model' => 'gpt-4.1-nano' }
    )
    expect(data.dig('providers', 0, 'models').pluck('id')).to eq(%w[gpt-4.1-mini gpt-4.1-nano])
    expect(response.body).not_to include('credential-1', 'base_url', 'api_key', 'secret')
    expect(Ai::CredentialResolver).to have_received(:resolve).with(for_consumer: :knowledge_graph_etl,
                                                                    account: 'community', provider: 'openai')
  end

  it 'normalizes exactly one Core transport prefix and saves audit metadata' do
    patch "/api/v1/knowledge_bases/#{base.id}/etl_settings",
          params: { provider: 'openai', model: 'gpt-4.1-mini', lock_version: base.lock_version }, as: :json

    expect(response).to have_http_status(:ok)
    expect(base.reload.attributes.slice('knowledge_graph_provider', 'knowledge_graph_model', 'updated_by_id')).to eq(
      'knowledge_graph_provider' => 'openai', 'knowledge_graph_model' => 'gpt-4.1-mini', 'updated_by_id' => user.id
    )
    expect(response.parsed_body.dig('data', 'provider')).to eq('openai')
    expect(response.parsed_body.dig('data', 'model')).to eq('gpt-4.1-mini')
  end

  it 'rejects missing fields, unlisted models, stale versions, archived bases, and tenant overlay use' do
    patch "/api/v1/knowledge_bases/#{base.id}/etl_settings", params: { lock_version: base.lock_version }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)

    patch "/api/v1/knowledge_bases/#{base.id}/etl_settings",
          params: { provider: 'openai', model: 'openai/custom-model', lock_version: base.lock_version }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)

    patch "/api/v1/knowledge_bases/#{base.id}/etl_settings",
          params: { provider: nil, model: nil, lock_version: base.lock_version + 1 }, as: :json
    expect(response).to have_http_status(:conflict)

    base.update!(status: 'archived')
    patch "/api/v1/knowledge_bases/#{base.id}/etl_settings",
          params: { provider: nil, model: nil, lock_version: base.lock_version }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'enforces the provider and model pair at the database level' do
    expect do
      KnowledgeBase.where(id: base.id).update_all(knowledge_graph_model: 'gpt-4.1-mini') # rubocop:disable Rails/SkipsModelValidations
    end.to raise_error(ActiveRecord::StatementInvalid, /knowledge_bases_graph_provider_model_pair_valid/)
  end

  it 'refuses settings when an extension hook is active even if the effective scope falls back to community' do
    allow(EvoExtensionPoints).to receive(:impl_for).and_call_original
    allow(EvoExtensionPoints).to receive(:impl_for).with(:runtime_context_current_id).and_return(nil)
    allow(EvoExtensionPoints).to receive(:impl_for).with(:runtime_context_with_scope).and_return(-> {})
    allow(RuntimeConfig).to receive(:account).and_return(nil)

    get "/api/v1/knowledge_bases/#{base.id}/etl_settings"

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body['error']).to eq('account_scope_unavailable')
    expect(Ai::CredentialResolver).not_to have_received(:resolve)
  end

  it 'allows the installation account UUID when no tenant extension hook is installed' do
    account_id = SecureRandom.uuid
    account_base = KnowledgeBase.create!(account_scope: account_id, name: 'Installation scope')
    allow(RuntimeConfig).to receive(:account).and_return({ 'id' => account_id })

    get "/api/v1/knowledge_bases/#{account_base.id}/etl_settings"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('data', 'inherited')).to eq('provider' => 'openai', 'model' => 'gpt-4.1-nano')
  end

  it 'keeps catalog entries from a working provider when another provider catalog is unavailable' do
    openrouter_credential = double(id: 'credential-2', provider: 'openrouter', base_url: nil) # rubocop:disable RSpec/VerifiedDoubles
    allow(Ai::CredentialResolver).to receive(:resolve) do |for_consumer:, account:, provider:|
      next unless for_consumer == :knowledge_graph_etl && account == 'community'

      provider == 'openai' ? credential : openrouter_credential
    end
    allow(EvoAiCoreService).to receive(:list_api_key_models) do |key_id, _headers|
      raise 'provider catalog unavailable' if key_id == 'credential-1'

      [{ 'value' => 'openrouter/openai/gpt-4.1-mini', 'label' => 'GPT 4.1 mini' }]
    end

    get "/api/v1/knowledge_bases/#{base.id}/etl_settings"

    expect(response).to have_http_status(:ok)
    providers = response.parsed_body.dig('data', 'providers')
    expect(providers.pluck('id')).to eq(['openrouter'])
    expect(providers.first.dig('models', 0, 'id')).to eq('openai/gpt-4.1-mini')
  end
end
