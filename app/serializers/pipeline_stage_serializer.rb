# frozen_string_literal: true

# PipelineStageSerializer - Optimized serialization for PipelineStage resources
#
# Plain Ruby module for Oj direct serialization
#
# Usage:
#   PipelineStageSerializer.serialize(@pipeline_stage)
#
module PipelineStageSerializer
  extend self

  # Serialize single PipelineStage
  #
  # @param pipeline_stage [PipelineStage] PipelineStage to serialize
  # @param options [Hash] Serialization options
  #
  # @return [Hash] Serialized pipeline stage ready for Oj
  #
  # Serialize the existing optional stage fields with the unchanged public payload.
  def serialize(pipeline_stage, include_item_count: false, stage_items: nil)
    result = {
      id: pipeline_stage.id,
      name: pipeline_stage.name,
      pipeline_id: pipeline_stage.pipeline_id,
      position: pipeline_stage.position,
      color: pipeline_stage.color,
      stage_type: pipeline_stage.stage_type,
      automation_rules: pipeline_stage.automation_rules || {},
      classification_profile: pipeline_stage.classification_profile || {},
      custom_fields: pipeline_stage.custom_fields || {},
      created_at: pipeline_stage.created_at&.iso8601,
      updated_at: pipeline_stage.updated_at&.iso8601
    }

    result.merge!(item_summary(pipeline_stage, stage_items)) if include_item_count
    result
  end

  # Keep all items in the totals, including completed ones not shown on the board.
  def item_summary(stage, preloaded)
    return { item_count: preloaded.size, total_value: preloaded.sum(&:services_total_value) } if preloaded

    { item_count: stage.item_count, total_value: stage.pipeline_items.sum(&:services_total_value) }
  end
  private :item_summary

  # Serialize collection of PipelineStages
  #
  # @param pipeline_stages [Array<PipelineStage>, ActiveRecord::Relation]
  #
  # @return [Array<Hash>] Array of serialized pipeline stages
  #
  def serialize_collection(pipeline_stages)
    return [] unless pipeline_stages

    pipeline_stages.map { |stage| serialize(stage) }
  end
end
