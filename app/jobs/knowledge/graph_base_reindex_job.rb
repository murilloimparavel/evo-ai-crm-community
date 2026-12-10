class Knowledge::GraphBaseReindexJob < ApplicationJob
  queue_as :low

  BATCH_SIZE = 100

  def perform(base_id, expected_profile, after_entry_id = nil)
    return :disabled unless Knowledge::GraphIndexer.enabled?

    base = KnowledgeBase.find_by(id: base_id)
    return :missing unless base
    return :inactive unless base.status == 'active'
    return :stale unless canonical_profile(Knowledge::GraphExtractor.profile_identity(base)) == canonical_profile(expected_profile)

    enqueue_page(base, expected_profile, after_entry_id)
  end

  private

  def enqueue_page(base, expected_profile, after_entry_id)
    entries = base.knowledge_entries.published
    entries = entries.where('knowledge_entries.id > ?', after_entry_id) if after_entry_id
    entry_ids = entries.order(id: :asc).limit(BATCH_SIZE).pluck(:id)
    entry_ids.each { |entry_id| Knowledge::GraphIndexJob.perform_later(entry_id) }
    Rails.logger.info("Knowledge graph profile reindex queued #{entry_ids.length} entries for base #{base.id}.")

    self.class.perform_later(base.id, expected_profile, entry_ids.last) if entry_ids.length == BATCH_SIZE
    :enqueued
  end

  def canonical_profile(profile)
    profile.to_h.transform_keys(&:to_s).sort.to_h
  end
end
