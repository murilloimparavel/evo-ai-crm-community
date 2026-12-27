# frozen_string_literal: true

module BotRuntime
  # Only repair a first-attempt skip. A later skip may follow an accepted
  # runtime batch whose acknowledgement was lost. Never reopen skipped_at.
  class ReconcileHistoryJob < ApplicationJob
    queue_as :scheduled_jobs
    PAGE = 20
    LEASE = 5.minutes
    MAX_ATTEMPTS = 6
    UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i

    def perform
      @bot_id = ENV['BOT_RUNTIME_HISTORY_BOT_ID']
      @agent_id = ENV['BOT_RUNTIME_HISTORY_AGENT_ID']
      return unless Config.enabled? && UUID.match?(@bot_id) && UUID.match?(@agent_id)

      candidates.limit(PAGE).pluck(:id).each { |id| reconcile(id) }
    end

    private

    def candidates
      Delivery.where(agent_bot_id: @bot_id, delivered_at: nil, skipped_at: 7.days.ago..Time.current)
              .where('next_attempt_at <= ?', Time.current)
              .where(<<~SQL.squish)
                (starts_with(skipped_reason, 'conversation_gate:') AND attempts = 1 AND last_error IS NULL AND lease_token IS NULL)
                OR starts_with(skipped_reason, 'repair:conversation_gate:')
              SQL
              .order(:next_attempt_at, :id)
    end

    def reserve(id, token)
      Delivery.transaction do
        row = candidates.lock('FOR UPDATE SKIP LOCKED').find_by(id: id)
        next unless row

        reason = row.skipped_reason.delete_prefix('repair:')
        row.update!(lease_token: token, next_attempt_at: LEASE.from_now, skipped_reason: "repair:#{reason}")
        row
      end
    end

    def reconcile(id)
      token = SecureRandom.uuid
      row = reserve(id, token)
      return unless row

      reason = row.skipped_reason.delete_prefix('repair:')
      message = row.message
      unless safe_target?(row, message)
        return finish(row, token, skipped_reason: "history_review:#{reason}")
      end

      delay = AgentBots::SessionSyncRateLimiter.acquire_delay
      return finish(row, token, next_attempt_at: delay.seconds.from_now) if delay.positive?

      # The Processor checks crm-message-UUID under its session lock, including
      # when it committed an earlier POST but the CRM missed its response.
      raise 'History not acknowledged' unless AgentBots::SessionSyncService.add_event_for_message(message) == true

      finish(row, token, skipped_reason: "history_synced:#{reason}", last_error: nil)
    rescue StandardError => e
      raise unless row

      attempts = row.attempts + 1
      state = attempts >= MAX_ATTEMPTS ? "history_review:#{reason}" : row.skipped_reason
      finish(row, token, attempts: attempts, last_error: e.class.name, skipped_reason: state,
             next_attempt_at: (30 * (2**[attempts, 5].min)).seconds.from_now)
    end

    def safe_target?(row, message)
      return false unless message&.incoming? && !message.private? && !message.imported?
      return false if message.content_attributes&.values_at('deleted', 'revoked_by_contact')&.any?
      return false unless message.content.to_s == row.message_content
      return false if Delivery.where(message_id: message.id).where.not(id: row.id).exists?

      conversation = message.conversation
      return false unless conversation.inbox_id == message.inbox_id && conversation.contact_id.present?
      return false unless message.sender_type == 'Contact' && message.sender_id == conversation.contact_id

      assignment = conversation.inbox.agent_bot_inbox
      bot = conversation.inbox.agent_bot
      assignment&.active? && assignment.created_at <= row.created_at &&
        bot&.id == row.agent_bot_id && bot.updated_at <= row.created_at &&
        AgentBots::SessionSyncAgentResolver.new(bot).call == @agent_id
    end

    def finish(row, token, **attributes)
      row.with_lock do
        row.update!(**attributes, lease_token: nil) if row.lease_token == token
      end
    end
  end
end
