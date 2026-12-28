# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Message, 'human reply ownership' do
  let(:inbox) { Inbox.create!(name: 'QA', channel: Channel::WebWidget.create!(website_url: 'https://qa.example.com')) }
  let(:contact) { Contact.create!(name: 'Synthetic') }
  let(:link) { ContactInbox.create!(inbox: inbox, contact: contact, source_id: SecureRandom.hex(6)) }
  let(:conversation) { Conversation.create!(inbox: inbox, contact: contact, contact_inbox: link) }
  let(:agent) { User.create!(name: 'QA', email: "qa-#{SecureRandom.hex(4)}@example.com") }

  before do
    inbox.members << agent
    conversation.update!(status: :open, label_list: %w[crcn_humano_atendendo])
  end

  def reply(**options)
    Message.create!({ conversation: conversation, inbox: inbox, sender: agent,
                      message_type: :outgoing, content: 'Resposta sintética' }.merge(options))
  end

  it 'does not assign on reply and preserves an explicit claim' do
    reply
    expect(conversation.reload.assignee_id).to be_nil
    conversation.update!(assignee: agent)
    other = User.create!(name: 'Other', email: "other-#{SecureRandom.hex(4)}@example.com")
    inbox.members << other
    reply(sender: other)
    expect(conversation.reload.assignee_id).to eq(agent.id)
  end

  it 'ignores notes, imports, failed sends, echoes and automated messages' do
    reply(private: true)
    reply(source: :imported)
    reply(status: :failed)
    reply(sender: nil)
    reply(content_attributes: { automation_rule_id: SecureRandom.uuid })
    expect(conversation.reload.assignee_id).to be_nil
  end

  it 'requires inbox membership and explicit human ownership' do
    inbox.members.delete(agent)
    reply
    expect(conversation.reload.assignee_id).to be_nil
    inbox.members << agent
    conversation.update!(label_list: %w[crcn_ia_conversando])
    reply
    expect(conversation.reload.assignee_id).to be_nil
  end
end
