# frozen_string_literal: true

require 'rails_helper'

RSpec.describe KnowledgeGraphFact, type: :model do
  let(:entry) do
    KnowledgeEntry.create!(account_scope: 'community', knowledge_base: KnowledgeBase.create!(account_scope: 'community', name: 'Graph'),
                           title: 'Article', body: 'Acme operates in Recife.', content_type: 'company', status: 'published')
  end
  let(:attributes) do
    { knowledge_entry: entry, source_digest: 'a' * 64, subject: 'Acme', predicate: 'operates_in',
      object: 'Recife', evidence: 'Acme operates in Recife.' }
  end

  it 'accepts an article-bound fact with a SHA256 source digest' do
    expect(described_class.new(attributes)).to be_valid
  end

  it 'rejects malformed digests and duplicate source tuples' do
    expect(described_class.new(attributes.merge(source_digest: 'stale'))).not_to be_valid
    described_class.create!(attributes)

    expect(described_class.new(attributes)).not_to be_valid
  end
end
