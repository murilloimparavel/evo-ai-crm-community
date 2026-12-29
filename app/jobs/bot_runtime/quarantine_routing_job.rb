# frozen_string_literal: true

module BotRuntime
  # Transfer responsibility, never replay an old event. The runtime may
  # quarantine AFTER returning 202, even when no further message arrives.
  class QuarantineRoutingJob < ApplicationJob
    queue_as :scheduled_jobs
    REGISTRY = 'bot_runtime:durable:v2:quarantine'
    BOT = 'sofia_orquestradora_crcn'
    MARKER = 'sofia_quarantine_routed_message'
    BLOCKED = /\A(?:turn_blocked:(?:legacy_pending|turn_quarantined):\d+|turn_quarantined:(?:legacy_pending|turn_quarantined))\z/

    def perform
      return unless Config.enabled?

      redis = Redis.new(**Redis::Config.app)
      candidates.find_each(batch_size: 100) do |delivery|
        route(delivery, redis)
      rescue StandardError => e
        Rails.logger.error({ event: 'sofia.queue_recovery_failed', error: e.class.name }.to_json)
      end
    ensure
      redis&.close
    end

    private

    def candidates
      Delivery.joins(:agent_bot, message: :conversation)
              .where(agent_bots: { name: BOT }, conversations: { status: :pending })
              .where(messages: { created_at: 1.hour.ago..Time.current, sender_type: 'Contact',
                                 private: false, message_type: :incoming, source: :live })
    end

    def route(delivery, redis)
      message = delivery.message
      conversation = message.conversation
      return unless confirmed?(delivery, conversation, redis)

      conversation.with_lock do
        message.reload
        next unless message.conversation_id == conversation.id && message.incoming? && message.live? && !message.private?
        next unless eligible?(conversation, message, delivery.reload)
        next unless confirmed?(delivery, conversation, redis)

        # No changes escape this lock if the queue handoff is rejected.
        conversation.team_id = nil if conversation.team_id.present?
        conversation.additional_attributes = conversation.additional_attributes.merge(MARKER => message.created_at.iso8601(6))
        conversation.save!
        raise ActiveRecord::Rollback unless conversation.queue_handoff!
      end
    end

    def confirmed?(delivery, conversation, redis)
      return true if BLOCKED.match?(delivery.skipped_reason.to_s)
      return false unless delivery.delivered_at

      contact = Digest::SHA256.digest(conversation.contact_id.to_s).unpack1('Q>') & 0x7FFFFFFFFFFFFFFF
      score = redis.zscore(REGISTRY, "bot_runtime:durable:v2:#{contact}:#{conversation.display_id}")
      score && score >= delivery.message.created_at.to_f * 1000
    end

    # Reopening proof is invalidated by the CRM on any assignment change.
    # An inherited team alone is insufficient: verify the original inbound,
    # its contact and absence of intervention in this exact reopened cycle.
    def inherited_team?(conversation, message)
      snapshot = conversation.additional_attributes['sofia_reopen_assignment_snapshot']
      return false unless snapshot.is_a?(Hash) && snapshot.key?('assignee_id') && snapshot['assignee_id'].nil?
      return false unless snapshot['team_id'] == conversation.team_id.to_s

      first = conversation.messages.incoming.live.find_by(id: snapshot['message_id'], sender_type: 'Contact',
                                                          sender_id: conversation.contact_id, private: false)
      return false unless first && first.created_at <= message.created_at

      !conversation.messages.where(sender_type: 'User').where('created_at >= ?', first.created_at).exists?
    end

    def eligible?(conversation, message, delivery)
      return false unless conversation.pending? && conversation.assignee_id.nil?
      return false if conversation.team_id && !inherited_team?(conversation, message)
      marker = conversation.additional_attributes[MARKER]
      return false if marker && Time.iso8601(marker) >= message.created_at
      return false unless delivery.message_id == message.id && message.sender_type == 'Contact'
      return false if conversation.contact.blocked? || conversation.contact_id != message.sender_id

      binding = conversation.inbox.agent_bot_inbox
      return false unless binding&.active? && binding.agent_bot_id == delivery.agent_bot_id &&
                          binding.should_process_conversation?(conversation)

      recent = conversation.messages.where('created_at >= ?', message.created_at).where.not(id: message.id)
      return false if recent.where(sender_type: 'User').where.not(message_type: :activity).exists?
      return false if recent.where(private: false, message_type: %i[outgoing template]).exists?
      return false if recent.where(private: false, message_type: :incoming).where('created_at > ?', message.created_at).exists?

      true
    end
  end
end
