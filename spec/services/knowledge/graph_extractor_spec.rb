require 'active_support/core_ext/numeric/bytes'
require 'active_support/core_ext/object/blank'
require 'climate_control'
require 'webmock/rspec'
require_relative '../../../app/services/knowledge/graph_extractor'

RSpec.describe Knowledge::GraphExtractor do
  SOURCE = 'O check-in começa às 14h na Pousada Central.'.freeze
  BASE_URL = 'http://127.0.0.1:9999/v1'.freeze
  ENDPOINT = "#{BASE_URL}/chat/completions".freeze

  let(:entry) { Struct.new(:body).new(SOURCE) }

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

  it 'returns an empty list only for a valid response with no supported facts' do
    stub_completion('{"triples":[]}')

    with_config do
      expect(described_class.call(entry)).to eq([])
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
      'KNOWLEDGE_GRAPH_LLM_BASE_URL' => BASE_URL,
      'KNOWLEDGE_GRAPH_LLM_MODEL' => 'local-model',
      'KNOWLEDGE_GRAPH_LLM_API_KEY' => 'synthetic-only-key'
    }.merge(overrides)
    ClimateControl.modify(values) { yield }
  end

  def stub_completion(content)
    body = { choices: [{ message: { content: content } }] }.to_json
    stub_envelope(body)
  end

  def stub_envelope(body)
    stub_request(:post, ENDPOINT).to_return(status: 200, headers: { 'Content-Type' => 'application/json' }, body: body)
  end
end
