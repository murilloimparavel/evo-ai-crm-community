# frozen_string_literal: true

require 'digest'

module KnowledgeRuntime
  # Internal primitive only: the caller must authenticate the conversation,
  # account, executing agent and delegation. No caller-controlled scope or
  # agent identifier is an authorization credential. Not exposed as an API.
  class Retrieval
    class InvalidRequest < StandardError; end

    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
    MAX_QUERY = 500
    MAX_BODY = 4_000

    def self.call(account_scope:, agent_id:, query:, limit: 5)
      validate!(account_scope, agent_id, query, limit)

      entries = search_entries(account_scope, agent_id, query, limit)
      results = entries.map { |entry| entry_result(entry) }
      return results unless ENV['KNOWLEDGE_GRAPH_RETRIEVAL_ENABLED'] == 'true'

      add_graph_results(results, account_scope, agent_id, query, limit)
    end

    def self.search_entries(account_scope, agent_id, query, limit)
      # A single SQL statement selects current bindings, base status and entry
      # status within the same database snapshot, before ranking and limiting.
      KnowledgeEntry.search_published(query.strip, limit: limit)
                    .joins(knowledge_base: :knowledge_agent_bindings)
                    .select('knowledge_entries.*, knowledge_bases.lock_version AS retrieved_base_version, ' \
                            'knowledge_bases.name AS retrieved_base_name')
                    .where(account_scope: account_scope)
                    .where(knowledge_bases: { account_scope: account_scope, status: 'active' })
                    .where(knowledge_agent_bindings: { account_scope: account_scope,
                                                       external_agent_id: agent_id, enabled: true })
                    .to_a
    end

    def self.entry_result(entry)
      { id: entry.id, knowledge_base_id: entry.knowledge_base_id,
        knowledge_base_name: entry.read_attribute(:retrieved_base_name), title: entry.title,
        body: entry.body.first(MAX_BODY), content_type: entry.content_type,
        source: entry.source, updated_at: entry.updated_at,
        base_version: entry.read_attribute(:retrieved_base_version), body_sha256: Digest::SHA256.hexdigest(entry.body),
        source_updated_at: entry.updated_at.iso8601(6) }
    end

    def self.add_graph_results(results, account_scope, agent_id, query, limit)
      graph_results = GraphRetrieval.call(account_scope: account_scope, agent_id: agent_id, query: query, limit: limit,
                                          existing_entry_ids: results.pluck(:id),
                                          additional_limit: [limit - results.length, 0].max)
      supplemental = []
      graph_results.each do |graph_result|
        existing = results.find { |result| result[:id] == graph_result[:id] }
        if existing
          # The lexical and graph statements may straddle an edit or a base move.
          version_fields = %i[knowledge_base_id base_version source_updated_at body_sha256]
          next unless existing.values_at(*version_fields) == graph_result.values_at(*version_fields)

          existing[:graph_paths] = graph_result[:graph_paths]
        else
          supplemental << graph_result
        end
      end
      results.concat(supplemental.first([limit - results.length, 0].max))
    end

    def self.validate!(account_scope, agent_id, query, limit)
      raise InvalidRequest unless account_scope.is_a?(String) && account_scope.present?
      raise InvalidRequest unless agent_id.to_s.match?(UUID)

      validate_query!(query)
      raise InvalidRequest unless limit.is_a?(Integer) && limit.between?(1, 10)
    end

    def self.validate_query!(query)
      raise InvalidRequest unless query.is_a?(String) && query.strip.present? && query.length <= MAX_QUERY
    end
    private_class_method :search_entries, :entry_result, :add_graph_results, :validate!, :validate_query!
  end
end
