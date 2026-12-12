module Knowledge
  class GraphIndexer
    CLAIM_LEASE = 10.minutes
    MAX_FACTS = 20
    FACT_FIELDS = %i[subject predicate object evidence].freeze

    class PermanentError < StandardError; end

    def self.enabled?
      ENV['KNOWLEDGE_GRAPH_ETL_ENABLED'] == 'true'
    end

    def self.call(entry_id)
      return :disabled unless enabled?

      claim = claim_entry(entry_id)
      return claim unless claim.is_a?(Hash)
      return :stale unless current_snapshot_matches?(entry_id, claim.fetch(:digest))

      facts = GraphExtractor.call(claim.fetch(:entry))
      normalized_facts = normalize_facts(facts, claim.fetch(:entry), claim.fetch(:digest))
      persist_facts(entry_id, claim.fetch(:digest), normalized_facts)
    rescue StandardError => e
      mark_failed(entry_id, claim&.fetch(:digest, nil), e) if claim.is_a?(Hash)
      raise
    end

    def self.claim_entry(entry_id)
      KnowledgeEntry.transaction do
        entry = KnowledgeEntry.lock.find_by(id: entry_id)
        claim_locked_entry(entry)
      end
    end

    def self.claim_locked_entry(entry)
      return :missing unless entry
      return reset_ineligible_entry(entry) unless eligible?(entry)

      profile = GraphExtractor.profile_identity(entry)
      digest = GraphDigest.call(entry, profile: profile)
      return :unchanged if entry.graph_index_status == 'indexed' && entry.graph_index_digest == digest
      return :in_progress if live_claim?(entry, digest)

      # rubocop:disable Rails/SkipsModelValidations
      entry.update_columns(graph_indexing_digest: digest, graph_indexing_started_at: Time.current,
                           graph_index_status: 'indexing', graph_index_error: nil)
      # rubocop:enable Rails/SkipsModelValidations
      { entry: entry, digest: digest, profile: profile }
    end

    def self.reset_ineligible_entry(entry)
      entry.knowledge_graph_facts.delete_all
      # rubocop:disable Rails/SkipsModelValidations
      entry.update_columns(graph_index_digest: nil, graph_indexing_digest: nil, graph_indexing_started_at: nil,
                           graph_index_status: 'pending', graph_index_error: nil)
      # rubocop:enable Rails/SkipsModelValidations
      :ineligible
    end

    def self.live_claim?(entry, digest)
      entry.graph_index_status == 'indexing' && entry.graph_indexing_digest == digest &&
        entry.graph_indexing_started_at && entry.graph_indexing_started_at > CLAIM_LEASE.ago
    end

    def self.current_snapshot_matches?(entry_id, digest)
      entry = KnowledgeEntry.includes(:knowledge_base).find_by(id: entry_id)
      entry && eligible?(entry) && GraphDigest.call(entry) == digest
    end

    def self.persist_facts(entry_id, digest, facts)
      KnowledgeEntry.transaction do
        entry = KnowledgeEntry.lock.find_by(id: entry_id)
        next :missing unless entry
        next :stale unless eligible?(entry) && GraphDigest.call(entry) == digest && entry.graph_indexing_digest == digest

        entry.knowledge_graph_facts.delete_all
        facts.each { |attributes| KnowledgeGraphFact.create!(attributes) }
        # rubocop:disable Rails/SkipsModelValidations
        entry.update_columns(graph_index_digest: digest, graph_indexing_digest: nil, graph_indexing_started_at: nil,
                             graph_index_status: 'indexed', graph_index_error: nil)
        # rubocop:enable Rails/SkipsModelValidations
        :indexed
      end
    end

    def self.normalize_facts(facts, entry, digest)
      raise PermanentError, 'extractor must return an array' unless facts.is_a?(Array)
      raise PermanentError, 'extractor returned too many facts' if facts.length > MAX_FACTS

      facts.each_with_object({}) do |fact, unique|
        values = normalize_fact(fact, entry)
        key = values.slice(:subject, :predicate, :object).values
        unique[key] ||= values.merge(knowledge_entry_id: entry.id, source_digest: digest)
      end.values
    end

    def self.normalize_fact(fact, entry)
      raise PermanentError, 'extractor fact must be a hash' unless fact.is_a?(Hash)

      values = FACT_FIELDS.to_h do |field|
        value = fact[field].to_s.strip
        raise PermanentError, "extractor fact missing #{field}" if value.blank?

        [field, value]
      end
      raise PermanentError, 'evidence is not present in the source article' unless entry.body.include?(values[:evidence])

      values
    end

    def self.mark_failed(entry_id, digest, error)
      return if digest.blank?

      KnowledgeEntry.transaction do
        entry = KnowledgeEntry.lock.find_by(id: entry_id)
        persist_failure_state(entry, digest, error)
      end
    rescue StandardError => e
      Rails.logger.warn("Knowledge graph indexing failure state could not be stored (#{e.class})")
    end

    def self.persist_failure_state(entry, digest, error)
      return unless entry && eligible?(entry) && GraphDigest.call(entry) == digest && entry.graph_indexing_digest == digest

      error_code = error.respond_to?(:code) ? error.code : error.class.name
      # rubocop:disable Rails/SkipsModelValidations
      entry.update_columns(graph_indexing_digest: nil, graph_indexing_started_at: nil,
                           graph_index_status: 'failed', graph_index_error: error_code.to_s.first(200))
      # rubocop:enable Rails/SkipsModelValidations
    end

    def self.eligible?(entry)
      return false unless entry.status == 'published' && entry.knowledge_base_id.present?

      KnowledgeBase.exists?(id: entry.knowledge_base_id, account_scope: entry.account_scope, status: 'active')
    end
    private_class_method :claim_entry, :claim_locked_entry, :reset_ineligible_entry, :live_claim?, :current_snapshot_matches?,
                         :normalize_facts, :normalize_fact, :persist_facts, :mark_failed, :persist_failure_state, :eligible?
  end
end
