class KnowledgeBase < ApplicationRecord
  has_many :knowledge_entries, dependent: :restrict_with_error
  has_many :knowledge_agent_bindings, dependent: :restrict_with_error
  after_commit :enqueue_graph_profile_reindex, on: :update

  before_validation { self.name = name.strip if name.is_a?(String) }
  validate :reserve_default_name
  validates :account_scope, :name, presence: true
  validates :name, length: { maximum: 200 }, uniqueness: { scope: :account_scope, case_sensitive: false }
  validates :description, length: { maximum: 1000 }, allow_nil: true
  validates :status, inclusion: { in: %w[active archived] }
  validates :knowledge_graph_provider, inclusion: { in: %w[openai openrouter] }, allow_nil: true
  validates :knowledge_graph_model, length: { maximum: 200 }, allow_nil: true
  validate :knowledge_graph_selection_is_complete

  private

  def reserve_default_name
    errors.add(:name, 'reserved for the default base') if !legacy_default? && name.to_s.casecmp?('Geral')
  end

  def knowledge_graph_selection_is_complete
    provider_present = knowledge_graph_provider.present?
    model_present = knowledge_graph_model.present?
    return if provider_present == model_present

    errors.add(:knowledge_graph_model, 'and provider must be selected together')
  end

  def enqueue_graph_profile_reindex
    profile_changed = saved_changes.keys.intersect?(%w[knowledge_graph_provider knowledge_graph_model])
    activated = saved_changes.dig('status', 1) == 'active'
    return unless (profile_changed || activated) && Knowledge::GraphIndexer.enabled? && status == 'active'

    Knowledge::GraphBaseReindexJob.perform_later(id, Knowledge::GraphExtractor.profile_identity(self))
  end
end
