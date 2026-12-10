# frozen_string_literal: true

class KnowledgeGraphFact < ApplicationRecord
  belongs_to :knowledge_entry

  validates :source_digest, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :subject, :predicate, :object, :evidence, presence: true
  validates :subject, :object, length: { maximum: 180 }
  validates :predicate, length: { maximum: 120 }
  validates :source_digest, uniqueness: { scope: %i[knowledge_entry_id subject predicate object] }
end
