# frozen_string_literal: true

module KnowledgeRuntime
  class GraphRetrieval
    MAX_BODY = 4_000
    MAX_SOURCE_BODY = 12_000
    MAX_QUERY_TOKENS = 32
    MAX_ENTITY_WORDS = 8
    CANDIDATE_PAGE_SIZE = 50
    MAX_CANDIDATES_SCANNED = 500
    FACT_PROJECTION = 'DISTINCT ON (knowledge_entries.id) knowledge_graph_facts.*, ' \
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
                      '(lower(knowledge_graph_facts.subject) IN (?) AND lower(knowledge_graph_facts.object) IN (?)) ' \
                      'AS retrieval_both_endpoint_match, ' \
                      'GREATEST(CASE WHEN lower(knowledge_graph_facts.subject) IN (?) ' \
                      'THEN char_length(knowledge_graph_facts.subject) ELSE 0 END, ' \
                      'CASE WHEN lower(knowledge_graph_facts.object) IN (?) ' \
                      'THEN char_length(knowledge_graph_facts.object) ELSE 0 END) AS retrieval_entity_specificity'

    # The keyword interface is shared with the lexical retrieval service.
    # rubocop:disable Metrics/ParameterLists
    def self.call(account_scope:, agent_id:, query:, limit:, existing_entry_ids:, additional_limit:)
      entities = entity_candidates(query)
      return [] if entities.empty?

      existing_ids = existing_entry_ids.first(limit)
      source_limit = [existing_ids.length + additional_limit, limit].min
      return [] if source_limit.zero?

      context = { account_scope: account_scope, agent_id: agent_id, entities: entities, existing_ids: existing_ids }
      candidates = graph_candidates(context)
      profile_cache = {}
      results = []
      offset = 0
      while offset < MAX_CANDIDATES_SCANNED && results.length < source_limit
        page = candidates.offset(offset).limit([CANDIDATE_PAGE_SIZE, MAX_CANDIDATES_SCANNED - offset].min).to_a
        break if page.empty?

        results.concat(page.filter_map { |fact| build_result(fact, entities, profile_cache) })
        offset += page.length
      end
      results.first(source_limit)
    end

    # rubocop:enable Metrics/ParameterLists

    def self.matching_facts(context)
      entities = context.fetch(:entities)
      KnowledgeGraphFact.joins(knowledge_entry: { knowledge_base: :knowledge_agent_bindings })
                        .select(fact_projection(entities))
                        .where(knowledge_entries: { account_scope: context.fetch(:account_scope), status: 'published',
                                                    graph_index_status: 'indexed' })
                        .where(knowledge_bases: { account_scope: context.fetch(:account_scope), status: 'active' })
                        .where(knowledge_agent_bindings: { account_scope: context.fetch(:account_scope),
                                                           external_agent_id: context.fetch(:agent_id), enabled: true })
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
    end
    private_class_method :matching_facts

    def self.fact_projection(entities)
      Arel.sql(FACT_PROJECTION, entities, entities, entities, entities)
    end
    private_class_method :fact_projection

    def self.graph_candidates(context)
      facts = matching_facts(context)
      existing_ids = context.fetch(:existing_ids)
      inner_sql = facts.to_sql
      candidates = KnowledgeGraphFact.from("(#{inner_sql}) AS graph_candidates")
                                     .select('graph_candidates.*')
      if existing_ids.any?
        candidates.order(Arel.sql('CASE WHEN graph_candidates.retrieval_entry_id IN ' \
                                  '(?) THEN 0 ELSE 1 END ASC, ' \
                                  'graph_candidates.retrieval_both_endpoint_match DESC, ' \
                                  'graph_candidates.retrieval_entity_specificity DESC, ' \
                                  'graph_candidates.retrieval_updated_at DESC, ' \
                                  'graph_candidates.retrieval_entry_id, graph_candidates.id', existing_ids))
      else
        candidates.order(Arel.sql('graph_candidates.retrieval_both_endpoint_match DESC, ' \
                                  'graph_candidates.retrieval_entity_specificity DESC, ' \
                                  'graph_candidates.retrieval_updated_at DESC, ' \
                                  'graph_candidates.retrieval_entry_id, graph_candidates.id'))
      end
    end
    private_class_method :graph_candidates

    def self.entity_candidates(query)
      tokens = query.to_s.scan(/[[:alnum:]][[:alnum:]'-]*/).first(MAX_QUERY_TOKENS)
      tokens.each_index.flat_map do |start|
        finish_limit = [start + MAX_ENTITY_WORDS, tokens.length].min
        (start...finish_limit).map { |finish| tokens[start..finish].join(' ').downcase }
      end.uniq
    end
    private_class_method :entity_candidates

    def self.projected_entry(fact)
      KnowledgeEntry.instantiate(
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
    end
    private_class_method :projected_entry

    def self.current_fact?(fact, entry, profile_cache)
      profile_key = [fact.read_attribute(:retrieval_graph_provider), fact.read_attribute(:retrieval_graph_model)]
      profile = profile_cache[profile_key] ||= begin
        projected_base = KnowledgeBase.instantiate('knowledge_graph_provider' => profile_key[0],
                                                   'knowledge_graph_model' => profile_key[1])
        Knowledge::GraphExtractor.profile_identity(projected_base)
      end
      current_digest = Knowledge::GraphDigest.call(entry, profile: profile)
      fact.source_digest == current_digest && entry.graph_index_digest == current_digest
    end
    private_class_method :current_fact?

    def self.build_result(fact, entities, profile_cache)
      entry = projected_entry(fact)
      return unless current_fact?(fact, entry, profile_cache)

      body_excerpt = entry.body.to_s.first(MAX_BODY)
      evidence = fact.evidence.to_s
      return if evidence.blank? || body_excerpt.exclude?(evidence)

      subject = fact.subject
      object = fact.object
      matched_entity = [subject, object].select { |entity| entities.include?(entity.downcase) }.max_by(&:length)
      return unless matched_entity

      graph_result(fact, entry, matched_entity, body_excerpt, evidence)
    end

    def self.graph_result(fact, entry, matched_entity, body_excerpt, evidence)
      subject = fact.subject
      object = fact.object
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
    private_class_method :graph_result
  end
end
