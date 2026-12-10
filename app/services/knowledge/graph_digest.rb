require 'digest'
require 'json'

module Knowledge
  class GraphDigest
    VERSION = 'knowledge-graph-v1'

    def self.call(entry)
      canonical_snapshot = {
        graph_version: VERSION,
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
