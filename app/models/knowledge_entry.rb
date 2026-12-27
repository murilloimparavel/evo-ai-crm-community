class KnowledgeEntry < ApplicationRecord
  attr_readonly :ingestion_type, :ingestion_name, :ingestion_digest

  belongs_to :knowledge_base, optional: true
  has_many :knowledge_graph_facts, dependent: :delete_all
  after_commit :enqueue_graph_index, on: %i[create update]
  validate :base_matches_scope

  CONTENT_TYPES = %w[faq rule company property].freeze
  STATUSES = %w[draft published archived].freeze
  GRAPH_INDEX_FIELDS = %w[title body content_type tags source knowledge_base_id status].freeze

  validates :title, :body, :content_type, presence: true
  validates :content_type, inclusion: { in: CONTENT_TYPES }
  validates :status, inclusion: { in: STATUSES }
  validates :title, length: { maximum: 250 }
  validates :tags, length: { maximum: 30 }
  validates :ingestion_type, inclusion: { in: %w[docx pdf] }, allow_nil: true
  validates :knowledge_base, :ingestion_name, :ingestion_digest, presence: true, if: :ingestion_type?
  validates :ingestion_name, length: { maximum: 180 }, if: :ingestion_type?
  validates :ingestion_digest, format: { with: /\A[0-9a-f]{64}\z/ }, uniqueness: { scope: %i[account_scope knowledge_base_id ingestion_type] },
                               if: :ingestion_type?
  validate :ingestion_metadata_is_complete
  validate :tags_are_strings

  scope :published, -> { where(status: 'published') }

  def self.search_published(query, limit: 5)
    Knowledge::EntrySearch.call(published, query: query, limit: limit)
  end

  private

  def base_matches_scope
    errors.add(:knowledge_base, 'belongs to another account') if knowledge_base && knowledge_base.account_scope != account_scope
  end

  def tags_are_strings
    errors.add(:tags, 'must contain strings') unless tags.is_a?(Array) && tags.all? { |tag| tag.is_a?(String) && tag.length <= 80 }
  end

  def ingestion_metadata_is_complete
    return if ingestion_type.present? || (ingestion_name.blank? && ingestion_digest.blank?)

    errors.add(:ingestion_type, 'is required when import metadata is present')
  end

  def enqueue_graph_index
    return unless Knowledge::GraphIndexer.enabled?
    return unless saved_changes.keys.intersect?(GRAPH_INDEX_FIELDS)
    return unless status == 'published' || saved_changes.dig('status', 0) == 'published'

    Knowledge::GraphIndexJob.perform_later(id)
  end
end
