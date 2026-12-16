# frozen_string_literal: true

class CreateKnowledgeGraphFactsAndAddGraphIndexState < ActiveRecord::Migration[7.0]
  def change
    change_table :knowledge_entries, bulk: true do |table|
      table.string :graph_index_digest, limit: 64
      table.string :graph_indexing_digest, limit: 64
      table.datetime :graph_indexing_started_at
      table.string :graph_index_status, limit: 16, null: false, default: 'pending'
      table.string :graph_index_error, limit: 512
    end

    add_check_constraint :knowledge_entries,
                         "graph_index_status IN ('pending', 'indexing', 'indexed', 'failed')",
                         name: 'knowledge_entries_graph_index_status_valid'
    add_check_constraint :knowledge_entries,
                         "(graph_index_digest IS NULL OR graph_index_digest ~ '^[0-9a-f]{64}$') AND " \
                         "(graph_indexing_digest IS NULL OR graph_indexing_digest ~ '^[0-9a-f]{64}$')",
                         name: 'knowledge_entries_graph_index_digests_valid'
    add_index :knowledge_entries, %i[graph_index_status graph_indexing_started_at],
              name: 'idx_knowledge_entries_graph_index_claim'

    create_graph_facts
  end

  private

  def create_graph_facts
    create_table :knowledge_graph_facts, id: :uuid do |t|
      t.references :knowledge_entry, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.string :source_digest, limit: 64, null: false
      t.string :subject, limit: 180, null: false
      t.string :predicate, limit: 120, null: false
      t.string :object, limit: 180, null: false
      t.text :evidence, null: false
      t.timestamps null: false
    end

    add_check_constraint :knowledge_graph_facts, "source_digest ~ '^[0-9a-f]{64}$'",
                         name: 'knowledge_graph_facts_source_digest_valid'
    add_index :knowledge_graph_facts,
              %i[knowledge_entry_id source_digest subject predicate object],
              unique: true, name: 'idx_knowledge_graph_facts_unique_tuple'
    add_index :knowledge_graph_facts, %i[knowledge_entry_id source_digest],
              name: 'idx_knowledge_graph_facts_entry_digest'
    add_index :knowledge_graph_facts, 'lower(subject)', name: 'idx_knowledge_graph_facts_lower_subject'
    add_index :knowledge_graph_facts, 'lower(object)', name: 'idx_knowledge_graph_facts_lower_object'
  end
end
