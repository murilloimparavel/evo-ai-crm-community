require 'digest'
require 'json'

module Knowledge
  class GraphDigest
    # Bump when graph extraction semantics change; old facts then require backfill.
    VERSION = 'knowledge-graph-v2'.freeze

    def self.call(entry, profile: nil)
      identity = profile || GraphExtractor.profile_identity(entry)
      profile_identity = identity.to_h.transform_keys(&:to_s).sort.to_h
      canonical_snapshot = {
        graph_version: VERSION,
        graph_profile: profile_identity,
        account_scope: entry.account_scope.to_s,
        knowledge_base_id: entry.knowledge_base_id.to_s,
        title: entry.title.to_s,
        body: entry.body.to_s,
        content_type: entry.content_type.to_s,
        tags: Array(entry.tags).map(&:to_s).sort,
        source: entry.source.to_s
      }
      Digest::SHA256.hexdigest(JSON.generate(canonical_snapshot))
    end
  end
end
