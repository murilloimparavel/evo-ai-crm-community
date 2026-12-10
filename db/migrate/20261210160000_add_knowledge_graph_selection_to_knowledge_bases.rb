# frozen_string_literal: true

class AddKnowledgeGraphSelectionToKnowledgeBases < ActiveRecord::Migration[7.0]
  def change
    add_column :knowledge_bases, :knowledge_graph_provider, :string, limit: 24
    add_column :knowledge_bases, :knowledge_graph_model, :string, limit: 200
    add_check_constraint :knowledge_bases,
                         "(knowledge_graph_provider IS NULL AND knowledge_graph_model IS NULL) OR " \
                         "(knowledge_graph_provider IS NOT NULL AND knowledge_graph_provider IN ('openai', 'openrouter') " \
                         "AND knowledge_graph_model IS NOT NULL " \
                         "AND btrim(knowledge_graph_model) <> '')",
                         name: 'knowledge_bases_graph_provider_model_pair_valid'
  end
end
