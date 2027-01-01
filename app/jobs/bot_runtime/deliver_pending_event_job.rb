# frozen_string_literal: true

module BotRuntime
  class DeliverPendingEventJob < ApplicationJob
    # ProcessMessageEventJob creates the delivery inside the journal lock.
    # A worker on another connection cannot see it until the commit.
    self.enqueue_after_transaction_commit = true
    queue_as :bot_runtime
    LEASE_DURATION = 10.minutes
    TURN_BLOCK_LIMIT = 5

    def perform(delivery_id)
      return unless Config.enabled?

      delivery = Delivery.find_by(id: delivery_id)
      return unless delivery

      token = SecureRandom.uuid
      claimed = claim(delivery, token)
      deliver(delivery, token) if claimed
    rescue StandardError => e
      raise unless claimed

      if e.is_a?(Client::TurnBlockedError)
        handle_turn_blocked(delivery, token, e)
        return
      end

      delay = [2**[delivery.attempts, 10].min, 600].min.seconds
      last_error = delivery.last_error.to_s.start_with?('ERR_TURN_BLOCKED:') ? delivery.last_error : e.class.name
      finalize(delivery, token, next_attempt_at: delay.from_now, last_error: last_error)
      Rails.logger.warn "[BotRuntime] Delivery pending id=#{delivery.id} error=#{e.class.name}"
    end

    private

    def handle_turn_blocked(delivery, token, error)
      reason = %w[legacy_pending turn_quarantined unknown_blocked].include?(error.reason) ? error.reason : 'unknown_blocked'
      previous_count = (delivery.last_error.to_s.match(/\AERR_TURN_BLOCKED:[a-z_]+:(\d+)\z/)&.captures&.first || 0).to_i
      blocked_count = previous_count + 1
      review = blocked_count >= TURN_BLOCK_LIMIT
      state = review ? "turn_quarantined:#{reason}" : "turn_blocked:#{reason}:#{blocked_count}"

      finalized = finalize(delivery, token, skipped_at: (Time.current if review), skipped_reason: state,
                                               next_attempt_at: (2**[blocked_count, 10].min).minutes.from_now,
                                               last_error: "ERR_TURN_BLOCKED:#{reason}:#{blocked_count}")
      return unless finalized

      log_turn_block(delivery, reason, review ? 'review' : 'blocked') if blocked_count == 1 || review
    end

    def log_turn_block(delivery, reason, phase)
      source_ref = Digest::SHA256.hexdigest(delivery.message_id.to_s)[0, 24]
      Rails.logger.warn({ event: 'sofia.crm', status: 409, reason: reason, source_ref: source_ref,
                          attempt: delivery.attempts, phase: phase }.to_json)
    end

    def claim(delivery, token)
      delivery.with_lock do
        next false if delivery.delivered_at || delivery.skipped_at || delivery.next_attempt_at > Time.current

        delivery.update!(attempts: delivery.attempts + 1, lease_token: token, next_attempt_at: LEASE_DURATION.from_now)
        true
      end
    end

    def deliver(delivery, token)
      # Never hold a database transaction while transcribing or making HTTP calls.
      message = delivery.message
      reason = eligibility_block_reason(delivery, message)
      return sync_history(delivery, token, message, reason) if reason&.start_with?('conversation_gate:')

      if reason
        finalize(delivery, token, skipped_at: Time.current, skipped_reason: reason)
        return
      end

      event = DelegationService.new(delivery.agent_bot, message, message.conversation).build_message_event
      event[:message_content] = delivery.message_content
      result = TranscriptionEnricher.enrich(event, in_progress_fallback: delivery.attempts >= 27)
      finish_enrichment(delivery, token, result, event)
    end

    def finish_enrichment(delivery, token, result, event)
      if result.in_progress
        finalize(delivery, token, next_attempt_at: 5.seconds.from_now)
        self.class.set(wait: 5.seconds).perform_later(delivery.id)
        return
      end

      fallback_needed = result.fallback_reasons.present? && !result.forward_to_agent
      raise 'Audio fallback delivery failed' if fallback_needed && !AudioFallbackService.deliver(event, reasons: result.fallback_reasons)

      return if result.forward_to_agent && !send_to_runtime(delivery, token, result.event)

      finalize(delivery, token, delivered_at: Time.current, skipped_reason: nil, last_error: nil)
    end

    # A lost HTTP response is not proof that the runtime rejected the turn.
    def send_to_runtime(delivery, token, event)
      boundary = resolution_boundary(delivery.message)
      event = event.merge(resolution: boundary) if boundary
      previous = delivery.skipped_reason
      return false unless record_route(delivery, token, 'runtime_in_flight')

      Client.new.send_event(event)
      true
    rescue CircuitBreaker::CircuitOpenError
      # An open breaker never attempted HTTP. Preserve any *earlier* uncertainty.
      record_route(delivery, token, previous)
      raise
    end

    # Only persisted CRM timestamps can separate a new live turn from quarantine.
    # A retry of a message created before the last resolution cannot cross it.
    def resolution_boundary(message)
      return unless message.live? && message.sender_type == 'Contact' && message.conversation.pending?

      resolved = message.conversation.reporting_events.where(name: 'conversation_resolved').maximum(:event_end_time)
      # Use the stored inbound clock even when nobody closed the conversation.
      return if resolved && resolved >= message.created_at
      if resolved.nil?
        return unless message.conversation.inbox.agent_bot_inbox&.agent_bot&.name == 'sofia_orquestradora_crcn'

        return { resolved_ms: 0, received_ms: (message.created_at.to_r * 1000).floor }
      end

      { resolved_ms: (resolved.to_r * 1000).floor, received_ms: (message.created_at.to_r * 1000).floor }
    end

    def eligibility_block_reason(delivery, message)
      return 'private_message' if message.private?
      return 'not_incoming' unless message.incoming?
      return 'message_unavailable' if message.content_attributes&.values_at('deleted', 'revoked_by_contact')&.any?

      assignment = message.conversation.inbox.agent_bot_inbox
      return 'bot_inactive' unless assignment&.active?

      assigned_ids = [assignment.agent_bot_id]
      assigned_ids << assignment.facebook_comment_agent_bot_id if message.conversation.post_conversation?
      return 'bot_assignment_changed' unless assigned_ids.compact.map(&:to_s).include?(delivery.agent_bot_id.to_s)

      if message.conversation.pending? && message.live? && message.sender_type == 'Contact' &&
         assignment.agent_bot&.name == 'sofia_orquestradora_crcn'
        resolved = message.conversation.reporting_events.where(name: 'conversation_resolved').maximum(:event_end_time)
        return 'before_last_resolution' if resolved && message.created_at <= resolved
      end

      return delivery.skipped_reason if delivery.skipped_reason&.start_with?('conversation_gate:')

      reason = assignment.processing_block_reason(message.conversation)
      "conversation_gate:#{reason}" if reason.present?
    end

    # skipped_at remains nil until the event is acknowledged. The durable
    # route prevents a retry from answering after a label/status changes.
    def sync_history(delivery, token, message, reason)
      if delivery.skipped_reason == 'runtime_in_flight'
        return finalize(delivery, token, skipped_at: Time.current, skipped_reason: 'runtime_outcome_unknown')
      end

      # SessionSyncService resolves the inbox's primary bot, never a different
      # Facebook comment bot. Do not copy that conversation across agents.
      if message.conversation.inbox.agent_bot_inbox.agent_bot_id != delivery.agent_bot_id
        return finalize(delivery, token, skipped_at: Time.current, skipped_reason: 'history_target_mismatch')
      end

      return unless record_route(delivery, token, reason)
      delay = AgentBots::SessionSyncRateLimiter.acquire_delay
      if delay.positive?
        finalize(delivery, token, next_attempt_at: delay.seconds.from_now)
        self.class.set(wait: delay.seconds).perform_later(delivery.id)
        return
      end

      raise 'Session sync not acknowledged' unless AgentBots::SessionSyncService.add_event_for_message(message) == true

      finalize(delivery, token, skipped_at: Time.current, skipped_reason: "history_synced:#{reason}", last_error: nil)
    end

    def record_route(delivery, token, reason)
      delivery.with_lock do
        next false unless delivery.lease_token == token

        delivery.update!(skipped_reason: reason)
        true
      end
    end

    def finalize(delivery, token, **attributes)
      delivery.with_lock do
        # An expired worker cannot acknowledge or postpone a newer attempt.
        next false unless delivery.lease_token == token

        delivery.update!(**attributes, lease_token: nil)
        true
      end
    end
  end
end
