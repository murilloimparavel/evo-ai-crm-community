# frozen_string_literal: true

class AgentBots::SofiaQueueRecoveryJob < ApplicationJob
  queue_as :high
  retry_on ActiveRecord::ConnectionNotEstablished, ActiveRecord::Deadlocked, wait: 30.seconds, attempts: 5

  def perform(conversation_id, contact_id, bot_id, message_id)
    conversation = Conversation.find_by(id: conversation_id)
    return unless conversation

    conversation.with_lock do
      return unless conversation.pending? && conversation.contact_id.to_s == contact_id.to_s
      return if conversation.assignee_id.present? || conversation.team_id.present?

      binding = conversation.inbox.agent_bot_inbox
      return unless binding&.active? && binding.agent_bot_id == bot_id && binding.agent_bot.name == 'sofia_orquestradora_crcn'

      return if binding.processing_block_reason(conversation).present?

      source = conversation.messages.incoming.reorder(created_at: :desc, id: :desc).first
      return unless source&.live? && !source.private? && source.id.to_s == message_id.to_s
      return unless source.sender_type == 'Contact' && source.sender_id == conversation.contact_id && source.created_at > 15.minutes.ago
      return if conversation.messages.outgoing.where(private: false).where("sender_type IS DISTINCT FROM 'AgentBot'")
                            .where('created_at >= ?', source.created_at).exists?

      conversation.queue_handoff!(expected_contact_id: contact_id.to_s)
    end
  end
end
