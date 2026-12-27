# frozen_string_literal: true

require 'rails_helper'
require 'webmock/rspec'

RSpec.describe Knowledge::GraphIndexer, '.call' do
  let(:account_scope) { 'community' }
  let(:agent_id) { SecureRandom.uuid }
  let(:base) { KnowledgeBase.create!(account_scope: account_scope, name: 'Graph integration') }
  let(:endpoint) { 'http://127.0.0.1:9999/v1/chat/completions' }

  # The integration example verifies the full lifecycle in one ordered flow.
  # rubocop:disable RSpec/ExampleLength, RSpec/MultipleExpectations
  it 'indexes through the real job, retrieves graph-only matches without model calls, reindexes updates, and honors revocation' do
    ClimateControl.modify(
      'KNOWLEDGE_GRAPH_ETL_ENABLED' => 'true',
      'KNOWLEDGE_RUNTIME_ACCOUNT_MODE' => 'community-single',
      'KNOWLEDGE_RUNTIME_ACCOUNT_SCOPE' => 'community',
      'KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED' => 'true',
      'KNOWLEDGE_GRAPH_LLM_BASE_URL' => 'http://127.0.0.1:9999/v1',
      'KNOWLEDGE_GRAPH_LLM_MODEL' => 'local-pipeline-test-model',
      'KNOWLEDGE_GRAPH_LLM_API_KEY' => 'synthetic-pipeline-test-key'
    ) do
      binding = KnowledgeAgentBinding.create!(account_scope: account_scope, knowledge_base: base,
                                              external_agent_id: agent_id, enabled: true)
      entry = KnowledgeEntry.create!(account_scope: account_scope, knowledge_base: base,
                                     title: 'Mountain reference',
                                     body: 'Mount Elbert is located in Colorado.',
                                     content_type: 'company', status: 'draft', source: 'synthetic mountain source')

      first_completion = completion_for(
        subject: 'Mount Elbert', predicate: 'located_in', object: 'Colorado',
        evidence: 'Mount Elbert is located in Colorado'
      )
      second_completion = completion_for(
        subject: 'Mount Elbert', predicate: 'located_in', object: 'Aspen',
        evidence: 'Mount Elbert is located near Aspen'
      )
      stub_request(:post, endpoint).to_return(
        { status: 200, headers: { 'Content-Type' => 'application/json' }, body: first_completion },
        { status: 200, headers: { 'Content-Type' => 'application/json' }, body: second_completion }
      )

      expect { entry.update!(status: 'published') }
        .to have_enqueued_job(Knowledge::GraphIndexJob).with(entry.id)
      expect(Knowledge::GraphIndexJob.perform_now(entry.id)).to eq(:indexed)
      expect(entry.reload.graph_index_status).to eq('indexed')
      expect(entry.knowledge_graph_facts.pluck(:predicate, :object)).to eq([%w[located_in Colorado]])
      expect(WebMock).to have_requested(:post, endpoint).once

      graph_only_query = 'Is Mount Elbert located in Oregon?'
      expect(KnowledgeEntry.search_published(graph_only_query).where(id: entry.id)).to be_empty

      2.times do
        result = KnowledgeRuntime::Retrieval.call(account_scope: account_scope, agent_id: agent_id,
                                                  query: graph_only_query)
        expect(result.map { |item| item[:id] }).to eq([entry.id])
        expect(result.first[:graph_paths]).to contain_exactly(
          a_hash_including(subject: 'Mount Elbert', predicate: 'located_in', object: 'Colorado',
                           evidence: 'Mount Elbert is located in Colorado', hops: 1)
        )
      end
      expect(WebMock).to have_requested(:post, endpoint).once

      entry.update!(body: 'Mount Elbert is located near Aspen.')
      expect(KnowledgeRuntime::Retrieval.call(account_scope: account_scope, agent_id: agent_id,
                                              query: graph_only_query)).to be_empty
      expect(Knowledge::GraphIndexJob.perform_now(entry.id)).to eq(:indexed)
      expect(entry.reload.graph_index_status).to eq('indexed')
      expect(entry.knowledge_graph_facts.pluck(:predicate, :object)).to eq([%w[located_in Aspen]])
      expect(WebMock).to have_requested(:post, endpoint).twice

      refreshed = KnowledgeRuntime::Retrieval.call(account_scope: account_scope, agent_id: agent_id,
                                                   query: graph_only_query)
      expect(refreshed.first[:graph_paths]).to contain_exactly(
        a_hash_including(subject: 'Mount Elbert', predicate: 'located_in', object: 'Aspen',
                         evidence: 'Mount Elbert is located near Aspen', hops: 1)
      )
      binding.update!(enabled: false)
      expect(KnowledgeRuntime::Retrieval.call(account_scope: account_scope, agent_id: agent_id,
                                              query: graph_only_query)).to be_empty
      expect(WebMock).to have_requested(:post, endpoint).twice
    end
  end

  # rubocop:enable RSpec/ExampleLength, RSpec/MultipleExpectations

  def completion_for(subject:, predicate:, object:, evidence:)
    content = { triples: [{ subject: subject, predicate: predicate, object: object, evidence: evidence }] }.to_json
    { choices: [{ message: { content: content } }] }.to_json
  end
end
