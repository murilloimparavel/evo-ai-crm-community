namespace :knowledge_graph do
  desc 'Enqueue active published knowledge entries for graph indexing'
  task backfill: :environment do
    entries = KnowledgeEntry.joins(:knowledge_base).where(status: 'published', knowledge_bases: { status: 'active' })
    entries = entries.where(knowledge_base_id: ENV['KNOWLEDGE_GRAPH_BASE_ID']) if ENV['KNOWLEDGE_GRAPH_BASE_ID'].present?
    KnowledgeGraphTasks.enqueue(entries)
  end

  desc 'Re-enqueue active published entries whose graph indexing failed'
  task retry_failed: :environment do
    entries = KnowledgeEntry.joins(:knowledge_base)
                            .where(status: 'published', graph_index_status: 'failed', knowledge_bases: { status: 'active' })
    entries = entries.where(knowledge_base_id: ENV['KNOWLEDGE_GRAPH_BASE_ID']) if ENV['KNOWLEDGE_GRAPH_BASE_ID'].present?
    KnowledgeGraphTasks.enqueue(entries)
  end
end

module KnowledgeGraphTasks
  module_function

  def enqueue(entries)
    unless Knowledge::GraphIndexer.enabled?
      puts 'Knowledge graph ETL is disabled; set KNOWLEDGE_GRAPH_ETL_ENABLED=true to enqueue work.'
      return
    end

    batch_size = ENV.fetch('KNOWLEDGE_GRAPH_BATCH_SIZE', '100').to_i.clamp(1, 500)
    max_jobs = ENV.fetch('KNOWLEDGE_GRAPH_MAX_JOBS', '1000').to_i.clamp(1, 10_000)
    cursor = ENV['KNOWLEDGE_GRAPH_AFTER_ID'].presence
    entries = entries.where('knowledge_entries.id > ?', cursor) if cursor
    ids = entries.reorder('knowledge_entries.id ASC').limit(max_jobs).pluck('knowledge_entries.id')
    enqueued = 0
    ids.each_slice(batch_size) do |batch|
      batch.each do |entry_id|
        Knowledge::GraphIndexJob.perform_later(entry_id)
        enqueued += 1
      end
    end
    puts "Enqueued #{enqueued} knowledge graph indexing jobs."
    puts "Resume with KNOWLEDGE_GRAPH_AFTER_ID=#{ids.last}" if ids.length == max_jobs
  end
end
