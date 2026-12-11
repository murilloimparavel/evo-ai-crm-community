module PipelineClassification
  class TransientBlockResumer
    BATCH_SIZE = 100
    DAILY_REASONS = %w[daily_cost_limit daily_conversation_limit].freeze
    PROVIDER_REASON = 'provider_circuit_open'.freeze

    def self.call(now: Time.current)
      Evaluator.retire_orphans!
      new(now: now).call
    end

    def initialize(now:)
      @now = now
    end

    def call
      return unless circuit_closed?

      candidates.find_each(batch_size: BATCH_SIZE) do |row|
        break if process(row) == :circuit_open
      end
    end

    private

    def circuit_closed?
      CircuitBreaker.new.check!(now: @now)
    rescue CircuitBreaker::Open
      false
    end

    def candidates
      scope = PipelineClassificationResult.where(status: 'blocked', reason: retry_reasons)
                                          .joins(:pipeline, :conversation, :pipeline_classification_catalog)
                                          .joins(state_join)
      scope = constrain_attempts_and_date(scope)
      scope.where(pipelines: { is_active: true })
           .where("pipeline_classification_catalogs.snapshot->'classification'->>'enabled' = 'true'")
           .where("pipeline_classification_catalogs.snapshot->'classification'->>'mode' IN ('observe', 'auto')")
           .limit(BATCH_SIZE)
    end

    def state_join
      <<~SQL.squish
        INNER JOIN pipeline_classification_states
          ON pipeline_classification_states.pipeline_id = pipeline_classification_results.pipeline_id
          AND pipeline_classification_states.conversation_id = pipeline_classification_results.conversation_id
          AND pipeline_classification_states.generation = pipeline_classification_results.generation
          AND pipeline_classification_states.revision = pipeline_classification_results.revision
      SQL
    end

    def retry_reasons
      budget_day_start ? [PROVIDER_REASON, *DAILY_REASONS] : [PROVIDER_REASON]
    end

    def budget_day_start
      return @budget_day_start if defined?(@budget_day_start)

      zone = Budget.settings['budget_timezone']
      @budget_day_start = (@now.in_time_zone(zone).beginning_of_day if zone && TZInfo::Timezone.all_identifiers.include?(zone))
    end

    def constrain_attempts_and_date(scope)
      if budget_day_start
        scope.where(
          <<~SQL.squish,
            (pipeline_classification_results.reason = ? AND pipeline_classification_results.attempt_count < 2)
            OR (pipeline_classification_results.reason IN (?) AND pipeline_classification_results.attempt_count = 0
            AND pipeline_classification_results.created_at < ?)
          SQL
          PROVIDER_REASON, DAILY_REASONS, budget_day_start
        )
      else
        scope.where(reason: PROVIDER_REASON).where('attempt_count < 2')
      end
    end

    def process(row)
      row.pipeline.with_lock do
        row.conversation.with_lock do
          state = PipelineClassificationState.find_by(pipeline_id: row.pipeline_id, conversation_id: row.conversation_id)
          next unless state

          state.lock!
          row.lock!
          process_locked(row, state)
        end
      end
    rescue CircuitBreaker::Open
      :circuit_open
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def process_locked(row, state)
      return unless retryable?(row)
      return :circuit_open unless circuit_closed?

      if DAILY_REASONS.include?(row.reason)
        resume_daily_block(row, state)
      else
        resume_provider_block(row, state)
      end
    end

    def retryable?(row)
      row.status == 'blocked' && ([PROVIDER_REASON] + DAILY_REASONS).include?(row.reason)
    end

    def resume_daily_block(row, state)
      return unless row.attempt_count.zero? && current_generation?(row, state)
      return unless older_than_budget_day?(row)

      invalid = invalid_reason(row)
      return cancel(row, invalid) if invalid && invalid != 'classification_expired'

      reset_generation(state, row, 'daily_budget_cycle_expired')
    end

    def resume_provider_block(row, state)
      invalid = invalid_reason(row)
      return reset_generation(state, row, 'provider_retry_cycle_expired') if invalid == 'classification_expired' && row.attempt_count.zero?
      return cancel(row, invalid) if invalid

      row.update!(status: 'reserved', reason: nil, next_attempt_at: nil, lease_expires_at: nil)
    end

    def invalid_reason(row)
      Evaluator.new(result: row, now: @now).send(:invalid_reason)
    end

    def current_generation?(row, state)
      state.generation == row.generation && state.revision == row.revision
    end

    def older_than_budget_day?(row)
      zone = Budget.settings['budget_timezone']
      zone && TZInfo::Timezone.all_identifiers.include?(zone) &&
        row.created_at.in_time_zone(zone).to_date < @now.in_time_zone(zone).to_date
    end

    def reset_generation(state, row, reason)
      Lifecycle.send(:reset!, state, row.pipeline, row.conversation,
                     source_id: state.source_incoming_message_id, now: @now, reason: reason)
    end

    def cancel(row, reason)
      row.update!(status: 'cancelled', reason: reason, next_attempt_at: nil, lease_expires_at: nil)
    end
  end
end
