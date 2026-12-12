require 'rails_helper'

RSpec.describe Knowledge::GraphIndexer do
  let(:base) { KnowledgeBase.create!(account_scope: 'community', name: "Graph #{SecureRandom.hex(4)}") }
  let(:entry) do
    KnowledgeEntry.create!(account_scope: 'community', knowledge_base: base, title: 'Pool', body: 'Blue Pool is heated.',
                           content_type: 'property', status: 'published')
  end

  around do |example|
    previous = ENV.fetch('KNOWLEDGE_GRAPH_ETL_ENABLED', nil)
    ENV['KNOWLEDGE_GRAPH_ETL_ENABLED'] = 'true'
    example.run
  ensure
    ENV['KNOWLEDGE_GRAPH_ETL_ENABLED'] = previous
    Current.reset
  end

  it 'indexes only active published entries and skips an unchanged digest' do
    allow(Knowledge::GraphExtractor).to receive(:call).and_return([
                                                                    { subject: 'Blue Pool', predicate: 'has_property', object: 'heated',
                                                                      evidence: 'Blue Pool is heated.' }
                                                                  ])

    expect(described_class.call(entry.id)).to eq(:indexed)
    expect(entry.reload.graph_index_status).to eq('indexed')
    expect(entry.knowledge_graph_facts.pluck(:subject, :predicate, :object, :source_digest)).to eq([
                                                                                                     ['Blue Pool', 'has_property', 'heated',
                                                                                                      Knowledge::GraphDigest.call(entry)]
                                                                                                   ])
    expect(described_class.call(entry.id)).to eq(:unchanged)
    expect(Knowledge::GraphExtractor).to have_received(:call).once
  end

  it 'uses a stable versioned digest of the article snapshot' do
    digest = Knowledge::GraphDigest.call(entry)
    expect(Knowledge::GraphDigest.call(entry.reload)).to eq(digest)

    entry.update!(body: 'Blue Pool is cold.')
    expect(Knowledge::GraphDigest.call(entry.reload)).not_to eq(digest)
    expect(Knowledge::GraphDigest::VERSION).to eq('knowledge-graph-v2')
  end

  it 'changes the digest and queues a paginated reindex when a base profile changes' do
    entry_id = entry.id
    base.update!(knowledge_graph_provider: 'openai', knowledge_graph_model: 'model-a')
    first_digest = Knowledge::GraphDigest.call(KnowledgeEntry.find(entry_id))
    expect(first_digest).to be_present

    expect do
      base.update!(knowledge_graph_model: 'model-b')
    end.to have_enqueued_job(Knowledge::GraphBaseReindexJob).with(
      base.id, hash_including(provider: 'openai', model: 'model-b')
    )

    expect(Knowledge::GraphDigest.call(KnowledgeEntry.find(entry_id))).not_to eq(first_digest)
  end

  it 'computes inherited profile identity without reading credentials or global configuration' do
    ClimateControl.modify(
      'KNOWLEDGE_GRAPH_LLM_BASE_URL' => '',
      'KNOWLEDGE_GRAPH_LLM_MODEL' => '',
      'KNOWLEDGE_GRAPH_LLM_API_KEY' => '',
      'KNOWLEDGE_GRAPH_PROFILE_REVISION' => 'installation-profile-test'
    ) do
      expect(Ai::CredentialResolver).not_to receive(:resolve)
      expect(Ai::CredentialResolver).not_to receive(:resolve_endpoint)
      expect(GlobalConfigService).not_to receive(:load)

      expect(Knowledge::GraphExtractor.profile_identity(entry)).to eq(
        provider: 'inherited', model: 'inherited', revision: 'installation-profile-test'
      )
    end
  end

  it 'rejects an extraction if the selected provider changes before persistence' do
    base.update!(knowledge_graph_provider: 'openai', knowledge_graph_model: 'model-a')
    allow(Knowledge::GraphExtractor).to receive(:call) do
      KnowledgeBase.find(base.id).update!(knowledge_graph_model: 'model-b')
      [{ subject: 'Blue Pool', predicate: 'has_property', object: 'heated', evidence: 'Blue Pool is heated.' }]
    end

    expect(described_class.call(entry.id)).to eq(:stale)
    expect(entry.reload.knowledge_graph_facts).to be_empty
    expect(entry.graph_index_digest).to be_nil
  end

  it 'stops an older base reindex campaign after the selection changes' do
    base.update!(knowledge_graph_provider: 'openai', knowledge_graph_model: 'model-a')
    old_profile = Knowledge::GraphExtractor.profile_identity(base)
    base.update!(knowledge_graph_model: 'model-b')

    expect(Knowledge::GraphIndexJob).not_to receive(:perform_later)
    result = Knowledge::GraphBaseReindexJob.perform_now(base.id, old_profile)
    expect(result).to eq(:stale)
  end

  it 'reindexes a base activated after its archived profile changed' do
    base.update!(knowledge_graph_provider: 'openai', knowledge_graph_model: 'model-a')
    base.update!(status: 'archived')
    base.update!(knowledge_graph_model: 'model-b')

    expect do
      base.update!(status: 'active')
    end.to have_enqueued_job(Knowledge::GraphBaseReindexJob).with(
      base.id, hash_including(provider: 'openai', model: 'model-b')
    )
  end

  it 'records an empty extraction as indexed and does not repeat it' do
    allow(Knowledge::GraphExtractor).to receive(:call).and_return([])

    expect(described_class.call(entry.id)).to eq(:indexed)
    expect(entry.reload.graph_index_digest).to eq(Knowledge::GraphDigest.call(entry))
    expect(entry.knowledge_graph_facts).to be_empty
    expect(described_class.call(entry.id)).to eq(:unchanged)
    expect(Knowledge::GraphExtractor).to have_received(:call).once
  end

  it 'does not overwrite facts when the article changes while extraction runs' do
    allow(Knowledge::GraphExtractor).to receive(:call) do |claimed_entry|
      KnowledgeEntry.find(claimed_entry.id).update!(body: 'Blue Pool is cold.')
      [{ subject: 'Blue Pool', predicate: 'has_property', object: 'heated', evidence: 'Blue Pool is heated.' }]
    end

    expect(described_class.call(entry.id)).to eq(:stale)
    expect(entry.reload.knowledge_graph_facts).to be_empty
    expect(entry.graph_index_digest).to be_nil
    allow(Knowledge::GraphExtractor).to receive(:call).and_return([
                                                                    { subject: 'Blue Pool', predicate: 'has_property', object: 'cold',
                                                                      evidence: 'Blue Pool is cold.' }
                                                                  ])
    expect(described_class.call(entry.id)).to eq(:indexed)
    expect(entry.reload.knowledge_graph_facts.pluck(:object)).to eq(['cold'])
  end

  it 'records extraction failures for manual retry and can recover' do
    allow(Knowledge::GraphExtractor).to receive(:call).and_raise(Knowledge::GraphExtractor::Error.new('configuration_missing'))

    expect { described_class.call(entry.id) }.to raise_error(Knowledge::GraphExtractor::Error)
    expect(entry.reload.graph_index_status).to eq('failed')
    expect(entry.graph_index_error).to eq('configuration_missing')

    allow(Knowledge::GraphExtractor).to receive(:call).and_return([])
    expect(described_class.call(entry.id)).to eq(:indexed)
    expect(entry.reload.graph_index_status).to eq('indexed')
  end

  it 'does not index drafts, inactive bases, or duplicate events with a live claim' do
    draft = KnowledgeEntry.create!(account_scope: 'community', knowledge_base: base, title: 'Draft', body: 'Text',
                                   content_type: 'rule', status: 'draft')
    expect(described_class.call(draft.id)).to eq(:ineligible)

    now_digest = Knowledge::GraphDigest.call(entry)
    # rubocop:disable Rails/SkipsModelValidations
    entry.update_columns(graph_index_status: 'indexing', graph_indexing_digest: now_digest,
                         graph_indexing_started_at: Time.current)
    # rubocop:enable Rails/SkipsModelValidations
    expect(Knowledge::GraphExtractor).not_to receive(:call)
    expect(described_class.call(entry.id)).to eq(:in_progress)

    base.update!(status: 'archived')
    expect(described_class.call(entry.id)).to eq(:ineligible)
    expect(entry.reload.graph_index_status).to eq('pending')
  end

  it 'requires the exact ETL flag value' do
    ENV['KNOWLEDGE_GRAPH_ETL_ENABLED'] = 'typo'
    expect(Knowledge::GraphExtractor).not_to receive(:call)
    expect(described_class.call(entry.id)).to eq(:disabled)
  end

  it 'enqueues after a published entry changes, but not while ETL is disabled' do
    draft = KnowledgeEntry.create!(account_scope: 'community', knowledge_base: base, title: 'Draft', body: 'Text',
                                   content_type: 'rule', status: 'draft')
    expect do
      draft.update!(status: 'published')
    end.to have_enqueued_job(Knowledge::GraphIndexJob).with(draft.id)

    ENV['KNOWLEDGE_GRAPH_ETL_ENABLED'] = 'false'
    expect do
      draft.update!(body: 'Updated text')
    end.not_to have_enqueued_job(Knowledge::GraphIndexJob)
  end
end
