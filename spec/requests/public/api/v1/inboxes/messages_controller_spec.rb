# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Public Inbound Messages API', type: :request do
  let(:api_channel) { Channel::Api.create! }
  let(:inbox) { Inbox.create!(name: 'API Inbox', channel: api_channel) }
  let(:contact) { Contact.create!(name: 'Ada Lovelace', email: "ada-#{SecureRandom.hex(4)}@test.com") }
  let(:contact_inbox) { ContactInbox.create!(inbox: inbox, contact: contact, source_id: SecureRandom.hex(8)) }
  let(:conversation) { Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox) }

  let(:path) do
    "/public/api/v1/inboxes/#{api_channel.identifier}/contacts/#{contact_inbox.source_id}" \
      "/conversations/#{conversation.display_id}/messages"
  end

  describe 'POST create with inline content' do
    # Inbound messages always carry content and have no template alternative, so
    # the deprecated-inline-content WARN must NOT fire here — it would spam the
    # signal meant to identify legacy OUTBOUND consumers (EVO-1720 [6.11]).
    it 'creates the incoming message without the legacy deprecated-content WARN' do
      allow(Rails.logger).to receive(:warn)

      expect do
        post path, params: { content: 'hello from a contact' },
                   headers: { 'X-Client-ID' => 'legacy-consumer' }, as: :json
      end.to change(conversation.messages, :count).by(1)

      expect(response).to have_http_status(:success)
      created = conversation.messages.last
      expect(created.message_type).to eq('incoming')
      expect(created.content).to eq('hello from a contact')
      expect(Rails.logger).not_to have_received(:warn).with(/deprecated inline content/)
    end
  end

  describe 'POST import' do
    let(:bridge_token) { "synthetic-airbnb-bridge-token-#{('x' * 32)}" }
    let(:payload) do
      {
        content: 'reply sent outside the CRM',
        source_id: 'stays:airbnb:stable-source-id',
        message_type: 'outgoing',
        external_created_at: '2026-10-14T21:25:26.000Z'
      }
    end
    let(:bridge_env_key) { 'STAYS_BRIDGE_AIRBNB_IMPORT_TOKEN' }
    let(:import_path) { "#{path}/import" }
    let(:bridge_headers) { { 'X-Stays-Bridge-Token' => bridge_token } }

    around do |example|
      original = ENV.fetch(bridge_env_key, nil)
      ENV[bridge_env_key] = bridge_token
      example.run
    ensure
      original.nil? ? ENV.delete(bridge_env_key) : ENV[bridge_env_key] = original
    end

    before do
      conversation.update!(custom_attributes: { stays_bridge_managed: true, stays_channel: 'airbnb' })
    end

    it 'persists imported direction and external timestamp and returns the message ID', :aggregate_failures do
      expect do
        post import_path, params: payload, headers: bridge_headers, as: :json
      end.to change(conversation.messages, :count).by(1)

      expect(response).to have_http_status(:ok)
      json = response.parsed_body
      message = conversation.messages.last
      expect(json['id']).to eq(message.id)
      expect(json['message_type']).to eq('outgoing')
      expect(message).to be_imported
      expect(message).to be_outgoing
      expect(message.external_created_at).to eq(payload[:external_created_at])
      expect(message.created_at.utc.iso8601(3)).to eq(payload[:external_created_at])
    end

    it 'returns the existing message for a repeated source_id without duplicating' do
      post import_path, params: payload, headers: bridge_headers, as: :json
      first_id = response.parsed_body['id']

      expect do
        post import_path, params: payload.merge(content: 'retry after uncertain response'), headers: bridge_headers, as: :json
      end.not_to change(conversation.messages, :count)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['id']).to eq(first_id)
      expect(conversation.messages.last.content).to eq(payload[:content])
    end

    it 'adds an image to an existing imported message only once on replay' do
      post import_path, params: payload, headers: bridge_headers, as: :json
      message = conversation.messages.last
      2.times do
        file = fixture_file_upload('product_image.png', 'image/png')
        post import_path, params: payload.merge(attachments: [file], attachment_ids: ['file-1']), headers: bridge_headers
        expect(response).to have_http_status(:ok)
      end
      expect(message.reload.attachments.count).to eq(1)
      expect(conversation.messages.count).to eq(1)
    end

    it 'imports a new incoming image and deduplicates a repeated upload' do
      2.times do
        file = fixture_file_upload('product_image.png', 'image/png')
        post import_path, params: payload.merge(message_type: 'incoming', attachments: [file], attachment_ids: ['file-2']), headers: bridge_headers
        expect(response).to have_http_status(:ok)
      end
      expect(conversation.messages.count).to eq(1)
      expect(conversation.messages.last.attachments.count).to eq(1)
    end

    it 'updates a prior unsupported-attachment notice when a retry imports the file' do
      notice = "The guest sent an attachment.\n\nAviso de anexo Stays: the file could not be processed."
      post import_path, params: payload.merge(content: notice, attachment_notice: true), headers: bridge_headers, as: :json
      message = conversation.messages.last

      file = fixture_file_upload('product_image.png', 'image/png')
      post import_path,
           params: payload.merge(content: 'The guest sent an attachment.', attachment_notice: false, attachments: [file],
                                 attachment_ids: ['file-retry']),
           headers: bridge_headers

      expect(response).to have_http_status(:ok)
      expect(message.reload.content).to eq('The guest sent an attachment.')
      expect(message.attachments.count).to eq(1)
    end

    it 'does not treat a real message containing the notice phrase as bridge-generated content' do
      original = 'Aviso de anexo Stays: this is part of the guest message.'
      post import_path, params: payload.merge(content: original, attachment_notice: false), headers: bridge_headers, as: :json
      message = conversation.messages.last

      post import_path,
           params: payload.merge(content: 'replayed with different content', attachment_notice: false),
           headers: bridge_headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(message.reload.content).to eq(original)
    end

    it 'rejects imports above the attachment count limit' do
      uploads = Array.new(Message::NUMBER_OF_PERMITTED_ATTACHMENTS.next) do
        fixture_file_upload('product_image.png', 'image/png')
      end
      ids = uploads.each_index.map { |index| "stays-file-#{index}" }

      post import_path, params: payload.merge(attachments: uploads, attachment_ids: ids), headers: bridge_headers

      expect(response).to have_http_status(:bad_request)
      expect(conversation.messages).to be_empty
    end

    it 'rejects unsupported message directions and missing source IDs' do
      post import_path, params: payload.merge(message_type: 'activity'), headers: bridge_headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      post import_path, params: payload.except(:source_id), headers: bridge_headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'rejects missing and invalid bridge tokens' do
      post import_path, params: payload, as: :json
      expect(response).to have_http_status(:unauthorized)

      post import_path, params: payload, headers: { 'X-Stays-Bridge-Token' => 'invalid-token' }, as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it 'authenticates Booking imports with the Booking-specific token' do
      booking_token = "synthetic-booking-bridge-token-#{('y' * 32)}"
      original = ENV.fetch('STAYS_BRIDGE_BOOKINGCOM_IMPORT_TOKEN', nil)
      ENV['STAYS_BRIDGE_BOOKINGCOM_IMPORT_TOKEN'] = booking_token
      conversation.update!(custom_attributes: { stays_bridge_managed: true, stays_channel: 'bookingcom' })

      post import_path, params: payload, headers: bridge_headers, as: :json
      expect(response).to have_http_status(:unauthorized)

      post import_path, params: payload, headers: { 'X-Stays-Bridge-Token' => booking_token }, as: :json
      expect(response).to have_http_status(:ok)
      expect(conversation.messages.last.source_id).to eq(payload[:source_id])
    ensure
      original.nil? ? ENV.delete('STAYS_BRIDGE_BOOKINGCOM_IMPORT_TOKEN') : ENV['STAYS_BRIDGE_BOOKINGCOM_IMPORT_TOKEN'] = original
    end

    it 'rejects an invalid external timestamp' do
      post import_path, params: payload.merge(external_created_at: 'not-a-timestamp'), headers: bridge_headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end
end
