# frozen_string_literal: true

require 'rails_helper'

RSpec.describe AgentBots::SessionSyncService do
  let(:conversation) do
    instance_double(Conversation, inbox: instance_double(Inbox, agent_bot: instance_double(AgentBot)), contact_id: 'contact-1')
  end
  let(:service) { described_class.new(conversation) }
  let(:message) do
    instance_double(
      Message,
      incoming?: false,
      sender_type: 'User',
      additional_attributes: {},
      id: 'message-1',
      content: 'Resposta do atendente',
      attachments: [],
      created_at: Time.zone.parse('2026-10-21 12:00:00')
    )
  end

  before do
    allow(service).to receive(:should_sync?).and_return(true)
    allow(service).to receive(:extract_agent_id).and_return('agent-1')
    allow(service).to receive(:build_session_id).and_return('session-1')
  end

  it 'sends human agent messages with distinct authorship and a stable idempotency key' do
    response = instance_double(Net::HTTPResponse, code: '201')
    request = nil
    allow(service).to receive(:make_request) do |*args|
      request = args
      response
    end

    expect(service.add_message_event(message)).to be(true)
    expect(request).to include(:post, '/api/v1/sessions/session-1/events')
    expect(request[2]).to include(
      author: 'human_agent',
      role: 'model',
      content: '[Mensagem do atendente humano] Resposta do atendente',
      invocation_id: 'crm-message-message-1'
    )
  end

  it 'identifies the pre-reservation invitation without changing its author or idempotency key' do
    allow(message).to receive(:additional_attributes).and_return(
      { 'template_params' => { 'name' => 'continuidade_prereserva_plataforma' } }
    )
    expect(service.send(:message_event_payload, message)).to include(
      author: 'human_agent', role: 'model', invocation_id: 'crm-message-message-1',
      content: '[Modelo de continuidade de pré-reserva] Resposta do atendente'
    )
  end

  it 'does not infer an invitation from text or an unrelated template' do
    allow(message).to receive(:additional_attributes).and_return({ 'template_params' => { 'name' => 'outro' } })
    allow(message).to receive(:content).and_return('[Modelo de continuidade de pré-reserva] Olá!')
    expect(service.send(:message_event_payload, message)[:content]).to start_with('[Mensagem do atendente humano]')
  end

  it 'keeps incoming messages in the user role without the human-agent prefix' do
    incoming = instance_double(
      Message,
      incoming?: true,
      sender_type: 'Contact',
      id: 'message-2',
      content: 'Preciso de ajuda',
      attachments: [],
      created_at: Time.zone.parse('2026-10-21 12:01:00')
    )
    response = instance_double(Net::HTTPResponse, code: '201')
    request = nil
    allow(service).to receive(:make_request) do |*args|
      request = args
      response
    end

    expect(service.add_message_event(incoming)).to be(true)
    expect(request).to include(:post, '/api/v1/sessions/session-1/events')
    expect(request[2]).to include(
      author: 'user',
      role: 'user',
      content: 'Preciso de ajuda',
      invocation_id: 'crm-message-message-2'
    )
  end

  it 'includes attachment type and count without exposing attachment details' do
    attachments = %w[image audio audio].map do |file_type|
      instance_double(Attachment, file_type: file_type, meta: {})
    end
    incoming = instance_double(
      Message,
      incoming?: true,
      sender_type: 'Contact',
      id: 'message-with-media',
      content: 'Veja isso',
      attachments: attachments,
      created_at: Time.zone.parse('2026-10-21 12:02:00')
    )
    response = instance_double(Net::HTTPResponse, code: '201')
    request = nil
    allow(service).to receive(:make_request) do |*args|
      request = args
      response
    end

    expect(service.add_message_event(incoming)).to be(true)
    expect(request[2][:content]).to eq("Veja isso\n[Mídia anexada: 1 imagem, 2 áudios]")
    expect(request[2][:content]).not_to include('url', 'filename', 'file_type')
  end

  it 'represents audio-only messages without inventing a transcript' do
    audio = instance_double(Attachment, file_type: 'audio', meta: {})
    incoming = instance_double(
      Message,
      incoming?: true,
      sender_type: 'Contact',
      id: 'audio-message',
      content: nil,
      attachments: [audio],
      created_at: Time.zone.parse('2026-10-21 12:03:00')
    )
    response = instance_double(Net::HTTPResponse, code: '201')
    request = nil
    allow(service).to receive(:make_request) do |*args|
      request = args
      response
    end

    expect(service.add_message_event(incoming)).to be(true)
    expect(request[2][:content]).to eq('[Mídia anexada: 1 áudio]')
  end

  it 'uses bounded, configurable HTTP timeouts' do
    expect(AgentBots::SessionSyncHttpClient.timeout_setting('MISSING_TIMEOUT', 2, max: 10)).to eq(2)

    previous = ENV.fetch('EVO_AI_PROCESSOR_READ_TIMEOUT_SECONDS', nil)
    ENV['EVO_AI_PROCESSOR_READ_TIMEOUT_SECONDS'] = '999'
    expect(AgentBots::SessionSyncHttpClient.timeout_setting('EVO_AI_PROCESSOR_READ_TIMEOUT_SECONDS', 5, max: 30)).to eq(30)
  ensure
    previous.nil? ? ENV.delete('EVO_AI_PROCESSOR_READ_TIMEOUT_SECONDS') : ENV['EVO_AI_PROCESSOR_READ_TIMEOUT_SECONDS'] = previous
  end

  it 'keeps transcripts and echoed response bodies out of session sync logs' do
    logs = []
    allow(Rails.logger).to receive(:debug) { |text = nil, &block| logs << (block ? block.call : text) }
    allow(Rails.logger).to receive(:error) { |text| logs << text }
    client = AgentBots::SessionSyncHttpClient.new
    http = instance_double(Net::HTTP)
    allow(client).to receive(:configure_http_client).and_return(http)
    response = instance_double(Net::HTTPResponse, code: '503', message: 'Busy', body: 'synthetic_transcript')
    expect(http).to receive(:request) do |req|
      expect(JSON.parse(req.body).fetch('content')).to eq('synthetic_transcript')
      response
    end
    client.request(:post, '/events', { content: 'synthetic_transcript' }, headers: {})
    expect(service.send(:log_sync_response, response, 'event', 'synthetic')).to be(false)
    expect(logs.join).not_to include('synthetic_transcript')
  end
end
