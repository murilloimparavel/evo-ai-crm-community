# frozen_string_literal: true

module KnowledgeRuntime
  class GraphRetrieval
    MAX_BODY = 4_000
    MAX_SOURCE_BODY = 12_000
    MAX_QUERY_TOKENS = 32
    MAX_ENTITY_WORDS = 8

    def self.call(account_scope:, agent_id:, query:, limit:, existing_entry_ids:, additional_limit:)
      entities = entity_candidates(query)
      return [] if entities.empty?

      existing_ids = existing_entry_ids.first(limit)
      source_limit = [existing_ids.length + additional_limit, limit].min
      return [] if source_limit.zero?

      entity_sql = entities.map { |entity| KnowledgeGraphFact.connection.quote(entity) }.join(', ')
      both_endpoint_match = "(lower(knowledge_graph_facts.subject) IN (#{entity_sql}) AND " \
                            "lower(knowledge_graph_facts.object) IN (#{entity_sql}))"
      specificity = "GREATEST(CASE WHEN lower(knowledge_graph_facts.subject) IN (#{entity_sql}) " \
                    'THEN char_length(knowledge_graph_facts.subject) ELSE 0 END, ' \
                    "CASE WHEN lower(knowledge_graph_facts.object) IN (#{entity_sql}) " \
                    'THEN char_length(knowledge_graph_facts.object) ELSE 0 END)'
      facts = KnowledgeGraphFact.joins(knowledge_entry: { knowledge_base: :knowledge_agent_bindings })
                                .select(Arel.sql('DISTINCT ON (knowledge_entries.id) knowledge_graph_facts.*, ' \
                                                 'knowledge_entries.id AS retrieval_entry_id, ' \
                                                 'knowledge_entries.account_scope AS retrieval_account_scope, ' \
                                                 'knowledge_entries.knowledge_base_id AS retrieval_base_id, ' \
                                                 'knowledge_entries.title AS retrieval_title, ' \
                                                 'knowledge_entries.body AS retrieval_body, ' \
                                                 'knowledge_entries.content_type AS retrieval_content_type, ' \
                                                 'knowledge_entries.source AS retrieval_source, ' \
                                                 'knowledge_entries.tags AS retrieval_tags, ' \
                                                 'knowledge_entries.updated_at AS retrieval_updated_at, ' \
                                                 'knowledge_entries.graph_index_digest AS retrieval_index_digest, ' \
                                                 'knowledge_bases.name AS retrieval_base_name, ' \
                                                 'knowledge_bases.lock_version AS retrieval_base_version, ' \
                                                 'knowledge_bases.knowledge_graph_provider AS retrieval_graph_provider, ' \
                                                 'knowledge_bases.knowledge_graph_model AS retrieval_graph_model, ' \
                                                 "#{both_endpoint_match} AS retrieval_both_endpoint_match, " \
                                                 "#{specificity} AS retrieval_entity_specificity"))
                                .where(knowledge_entries: { account_scope: account_scope, status: 'published',
                                                           graph_index_status: 'indexed' })
                                .where(knowledge_bases: { account_scope: account_scope, status: 'active' })
                                .where(knowledge_agent_bindings: { account_scope: account_scope,
                                                                   external_agent_id: agent_id, enabled: true })
                                .where('knowledge_graph_facts.source_digest = knowledge_entries.graph_index_digest')
                                .where('lower(knowledge_graph_facts.subject) IN (:entities) OR ' \
                                       'lower(knowledge_graph_facts.object) IN (:entities)', entities: entities)
                                .where('length(knowledge_entries.body) <= ?', MAX_SOURCE_BODY)
                                .where('btrim(knowledge_graph_facts.evidence) <> \'\' AND ' \
                                       'position(knowledge_graph_facts.evidence in ' \
                                       'substring(knowledge_entries.body from 1 for ?)) > 0', MAX_BODY)
                                .order(Arel.sql('knowledge_entries.id, retrieval_both_endpoint_match DESC, ' \
                                                'retrieval_entity_specificity DESC, ' \
                                                'knowledge_graph_facts.id'))
      inner_sql = facts.to_sql
      candidates = KnowledgeGraphFact.from("(#{inner_sql}) AS graph_candidates")
                                     .select('graph_candidates.*')
      if existing_ids.any?
        quoted_ids = existing_ids.map { |id| KnowledgeGraphFact.connection.quote(id) }.join(', ')
        candidates = candidates.order(Arel.sql("CASE WHEN graph_candidates.retrieval_entry_id IN " \
                                                "(#{quoted_ids}) THEN 0 ELSE 1 END ASC, " \
                                                'graph_candidates.retrieval_both_endpoint_match DESC, ' \
                                                'graph_candidates.retrieval_entity_specificity DESC, ' \
                                                'graph_candidates.retrieval_updated_at DESC'))
      else
        candidates = candidates.order(Arel.sql('graph_candidates.retrieval_both_endpoint_match DESC, ' \
                                               'graph_candidates.retrieval_entity_specificity DESC, ' \
                                               'graph_candidates.retrieval_updated_at DESC'))
      end
      profile_cache = {}
      candidates.limit(source_limit).filter_map { |fact| build_result(fact, entities, profile_cache) }
    end

    def self.entity_candidates(query)
      tokens = query.to_s.scan(/[[:alnum:]][[:alnum:]'-]*/).first(MAX_QUERY_TOKENS)
      tokens.each_index.flat_map do |start|
        finish_limit = [start + MAX_ENTITY_WORDS, tokens.length].min
        (start...finish_limit).map { |finish| tokens[start..finish].join(' ').downcase }
      end.uniq
    end
    private_class_method :entity_candidates

    def self.build_result(fact, entities, profile_cache)
      entry = KnowledgeEntry.instantiate(
        'id' => fact.read_attribute(:retrieval_entry_id),
        'account_scope' => fact.read_attribute(:retrieval_account_scope),
        'knowledge_base_id' => fact.read_attribute(:retrieval_base_id),
        'title' => fact.read_attribute(:retrieval_title),
        'body' => fact.read_attribute(:retrieval_body),
        'content_type' => fact.read_attribute(:retrieval_content_type),
        'source' => fact.read_attribute(:retrieval_source),
        'tags' => fact.read_attribute(:retrieval_tags),
        'updated_at' => fact.read_attribute(:retrieval_updated_at),
        'graph_index_digest' => fact.read_attribute(:retrieval_index_digest)
      )
      profile_key = [fact.read_attribute(:retrieval_graph_provider), fact.read_attribute(:retrieval_graph_model)]
      profile = profile_cache[profile_key] ||= begin
        projected_base = KnowledgeBase.instantiate('knowledge_graph_provider' => profile_key[0],
                                                   'knowledge_graph_model' => profile_key[1])
        Knowledge::GraphExtractor.profile_identity(projected_base)
      end
      current_digest = Knowledge::GraphDigest.call(entry, profile: profile)
      return unless fact.source_digest == current_digest && entry.graph_index_digest == current_digest

      body_excerpt = entry.body.to_s.first(MAX_BODY)
      evidence = fact.evidence.to_s
      return if evidence.blank? || !body_excerpt.include?(evidence)

      subject = fact.subject
      object = fact.object
      matched_entity = [subject, object].select { |entity| entities.include?(entity.downcase) }.max_by(&:length)
      return unless matched_entity

      {
        id: entry.id, knowledge_base_id: entry.knowledge_base_id,
        knowledge_base_name: fact.read_attribute(:retrieval_base_name), title: entry.title,
        body: body_excerpt, content_type: entry.content_type, source: entry.source,
        updated_at: entry.updated_at,
        base_version: fact.read_attribute(:retrieval_base_version),
        body_sha256: Digest::SHA256.hexdigest(entry.body), source_updated_at: entry.updated_at.iso8601(6),
        graph_paths: [{ matched_entity: matched_entity, subject: subject, predicate: fact.predicate, object: object,
                        path: [subject, fact.predicate, object], hops: 1, evidence: evidence }]
      }
    end
  end
end
