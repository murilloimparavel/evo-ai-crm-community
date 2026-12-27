# frozen_string_literal: true

module BotRuntime
  class Delivery < ApplicationRecord
    self.table_name = 'bot_runtime_deliveries'
    REVIEW_REASONS = %w[legacy_pending turn_quarantined unknown_blocked].freeze
    belongs_to :message
    belongs_to :agent_bot
    scope :due, -> { where(delivered_at: nil, skipped_at: nil).where('next_attempt_at <= ?', Time.current) }
    scope :review_required, lambda {
      where.not(skipped_at: nil).where(skipped_reason: REVIEW_REASONS.map { |reason| "turn_quarantined:#{reason}" })
    }

    # Internal review listing deliberately exposes a stable pseudonymous source
    # reference, never message content, contact data, or a replay action.
    def self.review_queue
      review_required.joins(:message).order(:skipped_at, :id)
                     .pluck('bot_runtime_deliveries.message_id', 'bot_runtime_deliveries.skipped_reason',
                            'bot_runtime_deliveries.attempts', 'bot_runtime_deliveries.skipped_at', 'messages.conversation_id')
                     .map do |message_id, skipped_reason, attempts, skipped_at, conversation_id|
        {
          source_ref: Digest::SHA256.hexdigest(message_id.to_s)[0, 24],
          conversation_ref: Digest::SHA256.hexdigest(conversation_id.to_s)[0, 24],
          reason: skipped_reason.delete_prefix('turn_quarantined:'),
          attempt: attempts,
          quarantined_at: skipped_at
        }
      end
    end
  end
end
