class AddIngestionMetadataToKnowledgeEntries < ActiveRecord::Migration[7.0]
  def change
    change_table :knowledge_entries, bulk: true do |table|
      table.string :ingestion_type, limit: 20
      table.string :ingestion_name, limit: 180
      table.string :ingestion_digest, limit: 64
    end

    add_check_constraint :knowledge_entries,
                         '(ingestion_type IS NULL AND ingestion_name IS NULL AND ingestion_digest IS NULL) OR ' \
                         '(ingestion_type IS NOT NULL AND ingestion_type IN (\'docx\', \'pdf\') AND ' \
                         'ingestion_name IS NOT NULL AND btrim(ingestion_name) <> \'\' AND ' \
                         'ingestion_digest IS NOT NULL AND ingestion_digest ~ \'^[0-9a-f]{64}$\' AND ' \
                         'knowledge_base_id IS NOT NULL)',
                         name: 'knowledge_entries_ingestion_metadata_complete'
    add_index :knowledge_entries, [:account_scope, :knowledge_base_id, :ingestion_type, :ingestion_digest],
              unique: true,
              where: 'ingestion_type IS NOT NULL',
              name: 'index_knowledge_entries_on_ingestion_identity'
  end
end
