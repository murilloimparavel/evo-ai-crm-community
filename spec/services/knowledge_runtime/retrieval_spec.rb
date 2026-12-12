# frozen_string_literal: true

require 'rails_helper'

RSpec.describe KnowledgeRuntime::Retrieval do
  let(:agent_id) { SecureRandom.uuid }
  let(:other_agent) { SecureRandom.uuid }
  let!(:base_a) { KnowledgeBase.create!(account_scope: 'a', name: 'A') }
  let!(:base_b) { KnowledgeBase.create!(account_scope: 'a', name: 'B') }
  let!(:base_other) { KnowledgeBase.create!(account_scope: 'b', name: 'C') }

  def entry(base, title, status = 'published')
    KnowledgeEntry.create!(account_scope: base.account_scope, knowledge_base: base, title: title,
                           body: 'piscina aquecida', content_type: 'faq', status: status)
  end

  def bind(base, agent, enabled: true)
    KnowledgeAgentBinding.create!(account_scope: base.account_scope, knowledge_base: base,
                                  external_agent_id: agent, enabled: enabled)
  end

  def index_graph(entry, subject:, predicate:, object:, evidence:)
    digest = Knowledge::GraphDigest.call(entry)
    entry.update!(graph_index_digest: digest, graph_index_status: 'indexed')
    KnowledgeGraphFact.create!(knowledge_entry: entry, source_digest: digest, subject: subject,
                               predicate: predicate, object: object, evidence: evidence)
  end

  def with_graph_retrieval
    previous = ENV.fetch('KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED', nil)
    ENV['KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED'] = 'true'
    yield
  ensure
    previous.nil? ? ENV.delete('KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED') : ENV['KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED'] = previous
  end

  def without_graph_retrieval
    previous = ENV.fetch('KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED', nil)
    ENV.delete('KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED')
    yield
  ensure
    previous.nil? ? ENV.delete('KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED') : ENV['KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED'] = previous
  end

  it 'filters scope, current bindings and publication before applying the limit' do
    accessible = entry(base_a, 'Piscina visível')
    entry(base_a, 'Piscina rascunho', 'draft')
    entry(base_b, 'Piscina privada')
    entry(base_other, 'Piscina estrangeira')
    bind(base_a, agent_id)
    bind(base_b, other_agent)
    bind(base_other, agent_id)
    results = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'piscina', limit: 1)
    expect(results.map { |item| item[:id] }).to eq([accessible.id])
    expect(described_class.call(account_scope: 'a', agent_id: SecureRandom.uuid, query: 'piscina')).to be_empty
  end

  it 'honors disabled bindings and archived bases on the next search' do
    entry(base_a, 'Piscina visível')
    binding = bind(base_a, agent_id)
    expect(described_class.call(account_scope: 'a', agent_id: agent_id, query: 'piscina').size).to eq(1)
    binding.update!(enabled: false)
    expect(described_class.call(account_scope: 'a', agent_id: agent_id, query: 'piscina')).to be_empty
    binding.update!(enabled: true)
    base_a.update!(status: 'archived')
    expect(described_class.call(account_scope: 'a', agent_id: agent_id, query: 'piscina')).to be_empty
  end

  it 'reads each base version in the same query as its result' do
    entry(base_a, 'Piscina A')
    entry(base_b, 'Piscina B')
    bind(base_a, agent_id)
    bind(base_b, agent_id)

    select_queries = 0
    subscriber = ActiveSupport::Notifications.subscribe('sql.active_record') do |_name, _start, _finish, _id, payload|
      select_queries += 1 if payload[:sql].match?(/\A\s*SELECT\b/i) && !payload[:cached]
    end

    results = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'piscina')

    expect(results.length).to eq(2)
    expect(results.map { |item| item[:base_version] }).to eq([base_a.lock_version, base_b.lock_version])
    expect(select_queries).to eq(1)
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  it 'rejects invalid inputs instead of broadening access' do
    expect { described_class.call(account_scope: 'a', agent_id: 'invalid', query: 'piscina') }
      .to raise_error(described_class::InvalidRequest)
    expect { described_class.call(account_scope: '', agent_id: agent_id, query: 'piscina') }
      .to raise_error(described_class::InvalidRequest)
    expect { described_class.call(account_scope: 'a', agent_id: agent_id, query: 'piscina', limit: 0) }
      .to raise_error(described_class::InvalidRequest)
  end

  it 'keeps the graph off by default and returns a current one-hop source when enabled' do # rubocop:disable RSpec/ExampleLength
    article = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: base_a, title: 'Registro operacional',
                                     body: 'A equipe Acme inaugurou uma unidade em Recife.',
                                     content_type: 'company', status: 'published', source: 'comunicado')
    index_graph(article, subject: 'Acme', predicate: 'opened_in', object: 'Recife',
                         evidence: 'Acme inaugurou uma unidade em Recife.')
    bind(base_a, agent_id)
    draft_article = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: base_a, title: 'Rascunho',
                                           body: 'Acme inaugurou uma unidade em Recife.',
                                           content_type: 'company', status: 'draft')
    index_graph(draft_article, subject: 'Acme', predicate: 'opened_in', object: 'Recife',
                               evidence: 'Acme inaugurou uma unidade em Recife.')
    bind(base_other, agent_id)
    foreign_article = KnowledgeEntry.create!(account_scope: 'b', knowledge_base: base_other, title: 'Registro estrangeiro',
                                             body: 'A equipe Acme inaugurou uma unidade em Recife.',
                                             content_type: 'company', status: 'published', source: 'outro')
    index_graph(foreign_article, subject: 'Acme', predicate: 'opened_in', object: 'Recife',
                                 evidence: 'Acme inaugurou uma unidade em Recife.')

    expect(Ai::CredentialResolver).not_to receive(:resolve)
    expect(Ai::CredentialResolver).not_to receive(:resolve_endpoint)
    expect(GlobalConfigService).not_to receive(:load)

    without_graph_retrieval do
      expect(described_class.call(account_scope: 'a', agent_id: agent_id, query: 'O que ocorreu na cidade Recife?')).to be_empty
    end

    with_graph_retrieval do
      results = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'O que ocorreu na cidade Recife?')
      expect(results.map { |result| result[:id] }).to eq([article.id])
      expect(results.first[:body]).to include(results.first[:graph_paths].first[:evidence])
      expect(results.first[:graph_paths]).to contain_exactly(
        a_hash_including(subject: 'Acme', predicate: 'opened_in', object: 'Recife', hops: 1,
                         evidence: 'Acme inaugurou uma unidade em Recife.')
      )
    end
  end

  it 'keeps the strongest lexical source ahead of a graph-only entity match' do
    lexical_article = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: base_a,
                                             title: 'Central de Reservas em Recife',
                                             body: 'Central de Reservas atende na cidade de Recife.',
                                             content_type: 'company', status: 'published')
    graph_article = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: base_b, title: 'Registro de operação',
                                           body: 'Acme inaugurou uma unidade em Recife.',
                                           content_type: 'company', status: 'published')
    index_graph(graph_article, subject: 'Acme', predicate: 'opened_in', object: 'Recife',
                               evidence: 'Acme inaugurou uma unidade em Recife.')
    bind(base_a, agent_id)
    bind(base_b, agent_id)

    with_graph_retrieval do
      results = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'Central de Reservas em Recife')

      expect(results.first[:id]).to eq(lexical_article.id)
      expect(results.map { |result| result[:id] }).to include(graph_article.id)
    end
  end

  it 'requires the complete entity label and rejects facts whose source digest is stale' do
    article = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: base_a, title: 'Registro da região',
                                     body: 'O relatório descreve a área conhecida como Recife Antigo.',
                                     content_type: 'company', status: 'published')
    index_graph(article, subject: 'Recife Antigo', predicate: 'part_of', object: 'Pernambuco',
                         evidence: 'área conhecida como Recife Antigo')
    bind(base_a, agent_id)

    with_graph_retrieval do
      partial = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'Recife')
      expect(partial.flat_map { |result| result[:graph_paths] || [] }).to be_empty

      exact = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'Me fale sobre Recife Antigo')
      expect(exact.flat_map { |result| result[:graph_paths] }).not_to be_empty

      article.update!(body: 'O relatório atualizado descreve a área conhecida como Recife Antigo.')
      stale = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'Me fale sobre Recife Antigo')
      expect(stale.flat_map { |result| result[:graph_paths] || [] }).to be_empty
    end
  end

  it 'paginates past stale graph candidates to return the next current fact' do
    current_entry = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: base_a, title: 'Fonte atual',
                                           body: 'Pereira opera no Centro.', content_type: 'company', status: 'published')
    index_graph(current_entry, subject: 'Pereira', predicate: 'operates_in', object: 'Centro',
                               evidence: 'Pereira opera no Centro.')

    12.times do |index|
      stale_entry = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: base_a, title: "Fonte antiga #{index}",
                                           body: 'Pereira opera no Centro.', content_type: 'company', status: 'published')
      index_graph(stale_entry, subject: 'Pereira', predicate: 'operates_in', object: 'Centro',
                               evidence: 'Pereira opera no Centro.')
      stale_entry.update!(body: 'Pereira opera no Centro. Informação atualizada.')
    end
    bind(base_a, agent_id)

    results = KnowledgeRuntime::GraphRetrieval.call(
      account_scope: 'a', agent_id: agent_id, query: 'Pereira', limit: 1,
      existing_entry_ids: [], additional_limit: 1
    )

    expect(results.map { |result| result[:id] }).to eq([current_entry.id])
  end

  it 'keeps each one-hop fact tied to its own base and rechecks revoked bindings' do # rubocop:disable RSpec/ExampleLength, RSpec/MultipleExpectations
    first_article = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: base_a, title: 'Registro A',
                                           body: 'Central fica na região de Bay.',
                                           content_type: 'company', status: 'published')
    second_article = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: base_b, title: 'Registro B',
                                            body: 'Central mantém uma parceria com Cedar.',
                                            content_type: 'company', status: 'published')
    third_base = KnowledgeBase.create!(account_scope: 'a', name: 'C')
    third_article = KnowledgeEntry.create!(account_scope: 'a', knowledge_base: third_base, title: 'Registro C',
                                           body: 'Central opera na região de Harbor.',
                                           content_type: 'company', status: 'published')
    index_graph(first_article, subject: 'Central', predicate: 'located_in', object: 'Bay',
                               evidence: 'Central fica na região de Bay.')
    index_graph(second_article, subject: 'Central', predicate: 'partners_with', object: 'Cedar',
                                evidence: 'Central mantém uma parceria com Cedar.')
    index_graph(third_article, subject: 'Central', predicate: 'operates_in', object: 'Harbor',
                               evidence: 'Central opera na região de Harbor.')
    first_binding = bind(base_a, agent_id)
    bind(base_b, agent_id)
    bind(third_base, agent_id)

    with_graph_retrieval do
      results = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'Central Bay Cedar')
      first_path = results.find { |result| result[:id] == first_article.id }[:graph_paths].first
      second_path = results.find { |result| result[:id] == second_article.id }[:graph_paths].first
      third_path = results.find { |result| result[:id] == third_article.id }[:graph_paths].first
      expect([first_path[:subject], first_path[:predicate], first_path[:object]]).to eq(%w[Central located_in Bay])
      expect([second_path[:subject], second_path[:predicate], second_path[:object]]).to eq(%w[Central partners_with Cedar])
      expect([third_path[:subject], third_path[:predicate], third_path[:object]]).to eq(%w[Central operates_in Harbor])
      expect(results.index { |result| result[:id] == first_article.id })
        .to be < results.index { |result| result[:id] == third_article.id }
      expect(results.index { |result| result[:id] == second_article.id })
        .to be < results.index { |result| result[:id] == third_article.id }
      expect(results.flat_map { |result| result[:graph_paths] }.length).to eq(3)

      first_binding.update!(enabled: false)
      revoked = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'Central Bay Cedar')
      expect(revoked.map { |result| result[:id] }).not_to include(first_article.id)
      expect(revoked.flat_map { |result| result[:graph_paths] || [] }
                    .none? { |path| path[:object] == 'Bay' }).to be(true)

      first_binding.update!(enabled: true)
      base_a.update!(status: 'archived')
      archived = described_class.call(account_scope: 'a', agent_id: agent_id, query: 'Central Bay Cedar')
      expect(archived.map { |result| result[:id] }).not_to include(first_article.id)
    end
  end
end
