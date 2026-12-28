# frozen_string_literal: true

require 'rails_helper'

RSpec.describe AutomationRules::ConversationActionHandlers do
  let(:host) do
    Class.new do
      include AutomationRules::ConversationActionHandlers

      def initialize(conversation)
        @conversation = conversation
      end

      public :add_label, :remove_label
      public :change_status
    end.new(conversation)
  end
  let(:conversation) do
    inbox = Inbox.create!(name: 'Synthetic', channel: Channel::WebWidget.create!(website_url: 'https://test.example.com'))
    contact = Contact.create!(name: 'Synthetic')
    link = ContactInbox.create!(inbox: inbox, contact: contact, source_id: SecureRandom.hex(4))
    Conversation.create!(inbox: inbox, contact: contact, contact_inbox: link)
  end
  let(:active_bot_inbox) do
    double(
      'active agent bot inbox',
      active?: true,
      should_process_conversation?: true,
      allows_conversation_status?: true,
      has_ignored_labels?: false,
      allows_conversation_labels?: true
    ).as_null_object
  end

  it 'keeps a queue handoff unassigned across automation, a retry and another inbound message' do
    conversation.update!(status: :pending, label_list: %w[crcn_ia_conversando])
    allow_any_instance_of(Inbox).to receive(:enable_auto_assignment?).and_return(true)
    expect(AutoAssignment::AgentAssignmentService).not_to receive(:new)
    expect(conversation.queue_handoff!).to be(true)
    stamp = conversation.reload.additional_attributes.fetch('sofia_queue_since')
    agent = User.create!(name: 'Synthetic', email: "qa-#{SecureRandom.hex(4)}@example.com")
    conversation.inbox.members << agent
    host.send(:assign_agent, [agent.id])
    host.send(:assign_team, [Team.create!(name: 'Synthetic').id])
    host.change_status(['pending'])
    host.remove_label(%w[crcn_humano_atendendo])
    host.add_label(%w[crcn_ia_conversando])
    Message.create!(conversation: conversation, inbox: conversation.inbox, sender: conversation.contact,
                    message_type: :incoming, content: 'Mais uma dúvida')
    expect(conversation.reload).to be_sofia_queue
    expect(conversation.label_list).to contain_exactly('crcn_humano_atendendo')
    expect(conversation.queue_handoff!).to be(true)
    expect(conversation.reload.additional_attributes.fetch('sofia_queue_since')).to eq(stamp)
    conversation.update!(assignee: User.create!(name: 'QA', email: "qa-#{SecureRandom.hex(4)}@example.com"))
    expect(conversation.reload.additional_attributes).not_to have_key('sofia_queue_since')
  end

  it 'keeps the human marker across a late AI rule and preserves unrelated tags' do
    conversation.update!(status: :pending, label_list: %w[reserva crcn_ia_conversando])
    host.add_label(%w[crcn_humano_atendendo])
    host.add_label(%w[crcn_ia_conversando suporte])
    expect(conversation.reload.label_list).to match_array(%w[reserva suporte crcn_humano_atendendo])
  end

  it 'does not mark an open conversation as handled by the AI' do
    conversation.open!
    host.add_label(%w[crcn_ia_conversando reserva])
    expect(conversation.reload.label_list).to match_array(%w[reserva])
  end

  it 'does not resurrect an old bot marker when a stale rule removes an unrelated label' do
    conversation.update!(status: :pending, label_list: %w[reserva crcn_ia_conversando])
    stale = host
    Conversation.find(conversation.id).bot_handoff!
    stale.remove_label(%w[reserva])
    expect(conversation.reload.label_list).to match_array(%w[crcn_humano_atendendo])
    expect(conversation).to be_open
  end

  it 'allows the bot marker while pending' do
    conversation.pending!
    host.add_label(%w[crcn_ia_conversando])
    expect(conversation.reload.label_list).to include('crcn_ia_conversando')
  end

  it 'keeps an unowned active-bot conversation pending when an automation opens it' do
    conversation.update!(status: :pending, label_list: %w[crcn_ia_conversando])
    allow_any_instance_of(Inbox).to receive(:active_bot?).and_return(true)

    host.change_status(['open'])

    expect(conversation.reload).to be_pending
  end

  it 'allows automation status changes when the human ownership marker is present' do
    conversation.update!(status: :pending, label_list: %w[crcn_humano_atendendo])
    allow_any_instance_of(Inbox).to receive(:active_bot?).and_return(true)

    host.change_status(['open'])

    expect(conversation.reload).to be_open
  end

  it 'returns an externally reopened unowned IA conversation to pending on the next customer message' do
    conversation.update!(status: :pending, label_list: %w[crcn_ia_conversando])
    conversation.update!(status: :open)
    allow_any_instance_of(Inbox).to receive_messages(active_bot?: true, agent_bot_inbox: active_bot_inbox)
    Message.create!(conversation: conversation, inbox: conversation.inbox, message_type: :activity,
                    content_attributes: { status_change: { from: 'pending', to: 'open', actor: { type: 'system' } } })
    previous_outgoing_count = conversation.messages.outgoing.count

    Message.create!(
      conversation: conversation,
      inbox: conversation.inbox,
      sender: conversation.contact,
      message_type: :incoming,
      content: 'Nova mensagem do cliente'
    )

    expect(conversation.reload).to be_pending
    expect(conversation.label_list).to include('crcn_ia_conversando')
    expect(conversation.messages.outgoing.count).to eq(previous_outgoing_count)
    expect(conversation.messages.incoming.count).to eq(1)
  end

  it 'does not return the conversation to the bot after a human reply' do
    conversation.update!(status: :pending, label_list: %w[crcn_ia_conversando])
    allow_any_instance_of(Inbox).to receive_messages(active_bot?: true, agent_bot_inbox: active_bot_inbox)
    prior_customer_message = Message.create!(
      conversation: conversation,
      inbox: conversation.inbox,
      sender: conversation.contact,
      message_type: :incoming,
      content: 'Primeira mensagem'
    )
    Message.create!(conversation: conversation, inbox: conversation.inbox, message_type: :activity,
                    content_attributes: { status_change: { from: 'pending', to: 'open', actor: { type: 'system' } } })
    Message.create!(
      conversation: conversation,
      inbox: conversation.inbox,
      sender_type: 'User',
      message_type: :outgoing,
      content: 'Resposta humana'
    )
    conversation.update!(status: :open)

    travel_to(prior_customer_message.created_at + 2.seconds) do
      Message.create!(
        conversation: conversation,
        inbox: conversation.inbox,
        sender: conversation.contact,
        message_type: :incoming,
        content: 'Nova resposta do cliente'
      )
    end

    expect(conversation.reload).to be_open
  end

  it 'does not reclaim an explicit manual opening, even across consecutive incoming messages' do
    conversation.update!(status: :open, label_list: %w[crcn_ia_conversando])
    allow_any_instance_of(Inbox).to receive_messages(active_bot?: true, agent_bot_inbox: active_bot_inbox)
    Message.create!(conversation: conversation, inbox: conversation.inbox, message_type: :activity,
                    content_attributes: { status_change: { from: 'pending', to: 'open', actor: { type: 'user' } } })
    2.times do
      Message.create!(conversation: conversation, inbox: conversation.inbox, sender: conversation.contact,
                      message_type: :incoming, content: 'Pedido')
      expect(conversation.reload).to be_open
    end
  end
end
