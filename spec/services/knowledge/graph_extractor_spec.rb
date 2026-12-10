require 'rails_helper'
require 'climate_control'
require 'webmock/rspec'
require_relative '../../../app/services/knowledge/graph_extractor'

RSpec.describe Knowledge::GraphExtractor do
  SOURCE = 'O check-in começa às 14h na Pousada Central.'.freeze
  BASE_URL = 'http://127.0.0.1:9999/v1'.freeze
  ENDPOINT = "#{BASE_URL}/chat/completions".freeze
  OPENROUTER_ENDPOINT = 'https://openrouter.ai/api/v1/chat/completions'.freeze

  let(:entry) { Struct.new(:body, :account_scope, :knowledge_base).new(SOURCE, 'community', nil) }

  before do
    allow(Ai::CredentialResolver).to receive(:resolve_endpoint).and_return(nil)
  end

  it 'fails closed while offline extraction is disabled' do
    with_config('KNOWLEDGE_GRAPH_ETL_ENABLED' => 'false') do
      expect { described_class.call(entry) }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq('extraction_disabled') }
    end
    expect(WebMock).not_to have_requested(:post, ENDPOINT)
  end

  it 'fails distinctly when opt-in configuration is missing' do
    with_config('KNOWLEDGE_GRAPH_LLM_BASE_URL' => '') do
      expect { described_class.call(entry) }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq('configuration_missing') }
    end
  end

  it 'accepts only explicit local HTTP endpoints or HTTPS endpoints' do
    with_config('KNOWLEDGE_GRAPH_LLM_BASE_URL' => 'http://example.test/v1') do
      expect { described_class.call(entry) }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq('configuration_invalid') }
    end
    expect(WebMock).not_to have_requested(:post, ENDPOINT)
  end

  it 'returns verified triples from a strict OpenAI-compatible completion without tools' do
    triple = { subject: 'check-in', predicate: 'starts_at', object: '14h', evidence: 'O check-in começa às 14h' }
    stub_completion(JSON.generate('triples' => [triple.transform_keys(&:to_s)]))

    with_config do
      expect(described_class.call(entry)).to eq([triple])
    end

    expect(WebMock).to have_requested(:post, ENDPOINT).with({}) { |request|
      payload = JSON.parse(request.body)
      payload['model'] == 'local-model' && payload['tools'].nil? && payload['messages'].last['content'].include?(SOURCE) &&
        request.headers['Authorization'] == 'Bearer synthetic-only-key'
    }.once
  end

  it 'preserves the legacy configured endpoint when its API key is intentionally omitted' do
    stub_completion('{"triples":[]}')

    with_config('KNOWLEDGE_GRAPH_LLM_API_KEY' => '') do
      expect(described_class.call(entry)).to eq([])
    end

    expect(WebMock).to have_requested(:post, ENDPOINT).with { |request|
      request.headers['Authorization'].nil? && JSON.parse(request.body)['model'] == 'local-model'
    }.once
  end

  it 'returns an empty list only for a valid response with no supported facts' do
    stub_completion('{"triples":[]}')

    with_config do
      expect(described_class.call(entry)).to eq([])
    end
  end

  it 'uses the literal selected OpenRouter catalogue model and never falls back to the dedicated env profile' do
    selected = Struct.new(:knowledge_graph_provider, :knowledge_graph_model, :account_scope)
                      .new('openrouter', 'openrouter/auto', 'community')
    selected_entry = Struct.new(:body, :account_scope, :knowledge_base).new(SOURCE, 'community', selected)
    endpoint = Ai::CredentialResolver::Endpoint.new(key: 'registry-key', base_url: nil, provider: 'openrouter')
    allow(Ai::CredentialResolver).to receive(:resolve_endpoint).and_return(endpoint)
    stub_request(:post, OPENROUTER_ENDPOINT).to_return_json(
      body: { choices: [{ message: { content: '{"triples":[]}' } }] }
    )

    with_config do
      expect(described_class.call(selected_entry)).to eq([])
    end

    expect(WebMock).to have_requested(:post, OPENROUTER_ENDPOINT).with { |request|
      JSON.parse(request.body)['model'] == 'openrouter/auto' &&
        request.headers['Authorization'] == 'Bearer registry-key'
    }.once
  end

  it 'does not fall back to inherited or legacy credentials when a base override is selected' do
    selected = Struct.new(:knowledge_graph_provider, :knowledge_graph_model, :account_scope)
                      .new('openai', 'gpt-test', 'community')
    selected_entry = Struct.new(:body, :account_scope, :knowledge_base).new(SOURCE, 'community', selected)

    with_config do
      expect { described_class.call(selected_entry) }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq('configuration_missing') }
    end
    expect(WebMock).not_to have_requested(:post, ENDPOINT)
  end

  it 'normalizes the inherited OpenRouter config exactly once' do
    endpoint = Ai::CredentialResolver::Endpoint.new(key: 'registry-key', base_url: nil, provider: 'openrouter')
    allow(Ai::CredentialResolver).to receive(:resolve_endpoint).and_return(endpoint)
    allow(Ai::CredentialResolver).to receive(:resolve).and_return(Struct.new(:provider).new('openrouter'))
    allow(GlobalConfigService).to receive(:load).with('OPENROUTER_MODEL', '').and_return('openrouter/openrouter/auto')

    with_config('KNOWLEDGE_GRAPH_LLM_BASE_URL' => '', 'KNOWLEDGE_GRAPH_LLM_MODEL' => '',
                'KNOWLEDGE_GRAPH_LLM_API_KEY' => '') do
      expect(Knowledge::GraphProfile.resolve(entry).model).to eq('openrouter/auto')
      expect(described_class.inherited_profile).to eq(provider: 'openrouter', model: 'openrouter/auto')
    end
  end

  it 'keeps the legacy endpoint destination in a digest without serializing the URL' do
    identity = nil
    with_config do
      identity = described_class.profile_identity(entry)
    end
    expect(identity).to include(provider: 'legacy_openai_compatible')
    expect(identity.fetch(:model)).to include('local-model')
    expect(identity.fetch(:model)).not_to include(BASE_URL)
  end

  it 'keeps inherited digest identity independent of registry and configuration reads' do
    with_config('KNOWLEDGE_GRAPH_LLM_BASE_URL' => '', 'KNOWLEDGE_GRAPH_LLM_MODEL' => '',
                'KNOWLEDGE_GRAPH_LLM_API_KEY' => '', 'KNOWLEDGE_GRAPH_PROFILE_REVISION' => '') do
      expect(GlobalConfigService).not_to receive(:load)
      expect(Ai::CredentialResolver).not_to receive(:resolve)
      expect(described_class.profile_identity(entry)).to eq(
        provider: 'inherited', model: 'inherited', revision: Knowledge::GraphProfile::PROFILE_REVISION
      )
    end
  end

  it 'rejects inferred facts whose terms are not supported by literal evidence' do
    invalid = { subject: 'check-in', predicate: 'starts_at', object: '13h', evidence: 'O check-in começa às 14h' }
    stub_completion(JSON.generate('triples' => [invalid.transform_keys(&:to_s)]))

    with_config do
      expect { described_class.call(entry) }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq('unsupported_triple') }
    end
  end

  it 'rejects non-allowlisted predicates and malformed JSON' do
    invalid = { subject: 'check-in', predicate: 'implies', object: '14h', evidence: 'O check-in começa às 14h' }
    stub_completion(JSON.generate('triples' => [invalid.transform_keys(&:to_s)]))
    with_config do
      expect { described_class.call(entry) }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq('unsupported_triple') }
    end

    stub_completion('not JSON')
    with_config do
      expect { described_class.call(entry) }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq('invalid_response') }
    end

    ['[]', '{"choices":"invalid"}', '{"choices":{"message":{"content":"{}"}}}'].each do |envelope|
      stub_envelope(envelope)
      with_config do
        expect { described_class.call(entry) }
          .to raise_error(described_class::Error) { |error| expect(error.code).to eq('invalid_response') }
      end
    end
  end

  it 'raises distinct errors for upstream failures and timeouts' do
    stub_request(:post, ENDPOINT).to_return(status: 503, body: 'fixture failure')
    with_config do
      expect { described_class.call(entry) }
        .to raise_error(described_class::Error) do |error|
          expect(error.code).to eq('upstream_error')
          expect(error.transient?).to be(true)
        end
    end

    stub_request(:post, ENDPOINT).to_return(status: 401, body: 'fixture unauthorized')
    with_config do
      expect { described_class.call(entry) }
        .to raise_error(described_class::Error) { |error| expect(error.transient?).to be(false) }
    end

    stub_request(:post, ENDPOINT).to_timeout
    with_config do
      expect { described_class.call(entry) }
        .to raise_error(described_class::Error) do |error|
          expect(error.code).to eq('request_timeout')
          expect(error.transient?).to be(true)
        end
    end
  end

  def with_config(overrides = {})
    values = {
      'KNOWLEDGE_GRAPH_ETL_ENABLED' => 'true',
      'KNOWLEDGE_RUNTIME_ACCOUNT_MODE' => 'community-single',
      'KNOWLEDGE_RUNTIME_ACCOUNT_SCOPE' => 'community',
      'KNOWLEDGE_GRAPH_LLM_BASE_URL' => BASE_URL,
      'KNOWLEDGE_GRAPH_LLM_MODEL' => 'local-model',
      'KNOWLEDGE_GRAPH_LLM_API_KEY' => 'synthetic-only-key'
    }.merge(overrides)
    ClimateControl.modify(values) { yield }
  end

  it 'fails closed for a knowledge base outside the attested installation scope' do
    foreign_entry = Struct.new(:body, :account_scope, :knowledge_base).new(SOURCE, 'another-account', nil)

    with_config do
      expect { described_class.call(foreign_entry) }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq('account_scope_unavailable') }
    end
    expect(WebMock).not_to have_requested(:post, ENDPOINT)
  end

  def stub_completion(content)
    body = { choices: [{ message: { content: content } }] }.to_json
    stub_envelope(body)
  end

  def stub_envelope(body)
    stub_request(:post, ENDPOINT).to_return(status: 200, headers: { 'Content-Type' => 'application/json' }, body: body)
  end
end
