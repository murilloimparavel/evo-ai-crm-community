# frozen_string_literal: true

require 'rails_helper'
require 'socket'
require 'timeout'

# Opt-in only. A local test runtime and isolated Redis are required.
RSpec.describe 'Sofia HTTP loopback', type: :request do
  let(:inbox) { Inbox.create!(name: 'Local', channel: Channel::WebWidget.create!(website_url: 'https://qa.example.com')) }
  let(:contact) { Contact.create!(name: 'Synthetic') }
  let(:link) { ContactInbox.create!(inbox: inbox, contact: contact, source_id: SecureRandom.hex(6)) }
  let(:conversation) { Conversation.create!(inbox: inbox, contact: contact, contact_inbox: link) }
  let(:bot) { AgentBot.create!(name: 'Synthetic', outgoing_url: "#{@url}/ai", debounce_time: 0, delay_per_character: 0) }

  around do |example|
    skip 'requires isolated local runtime' unless ENV['SOFIA_LOOPBACK'] == '1'
    raise 'loopback only' unless Rails.env.test? && BotRuntime::Config.url.match?(%r{\Ahttp://127\.0\.0\.1:\d+\z})
    TCPServer.open('127.0.0.1', 0) do |server|
      @server = server
      @url = "http://127.0.0.1:#{server.addr[1]}"
      example.run
    end
  end

  before do
    allow(BotRuntime::Config).to receive(:postback_base_url).and_return(@url)
    AgentBotInbox.create!(inbox: inbox, agent_bot: bot, allowed_conversation_statuses: ['pending'])
    inbox.reload
    conversation.update!(status: :pending, label_list: %w[crcn_ia_conversando])
  end

  def deliver(text)
    msg = Message.create!(conversation: conversation, inbox: inbox, sender: contact, message_type: :incoming, content: text)
    journal = BotRuntime::MessageEvent.find_by!(message: msg)
    BotRuntime::ProcessMessageEventJob.perform_now(journal.id)
    expect(journal.reload.processed_at).to be_present
    delivery = BotRuntime::Delivery.find_by!(message: msg, agent_bot: bot)
    BotRuntime::DeliverPendingEventJob.perform_now(delivery.id)
    expect(delivery.reload.delivered_at).to be_present
    msg
  end

  def exchange(expected_path)
    Timeout.timeout(35) do
      socket = @server.accept
      begin
        expect(socket.gets.split.first(2)).to eq(['POST', expected_path])
        headers = {}
        while (line = socket.gets) && !line.strip.empty?
          key, value = line.split(':', 2)
          headers[key.downcase] = value.strip
        end
        payload = JSON.parse(socket.read(Integer(headers.fetch('content-length'))))
        code, body = yield payload, headers
        socket.write("HTTP/1.1 #{code} QA\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}")
      ensure
        socket.close
      end
    end
  end

  def ai(answer)
    exchange('/ai') do |payload, _|
      expect(payload.fetch('method')).to eq('message/send')
      yield payload.dig('params', 'message', 'parts').first.fetch('text') if block_given?
      [200, { jsonrpc: '2.0', id: payload['id'], result: { artifacts: [{ parts: [{ type: 'text', text: answer }] }] } }.to_json]
    end
  end

  def callback(ids, expected)
    path = "/webhooks/bot_runtime/postback/#{conversation.display_id}"
    exchange(path) do |payload, headers|
      expect(payload.fetch('source_message_ids')).to match_array(ids)
      expect(payload.fetch('source_agent_bot_id')).to eq(bot.id)
      post path, params: payload, headers: { 'X-Bot-Runtime-Secret' => headers.fetch('x-bot-runtime-secret') }, as: :json
      expect(response.status).to eq(expected)
      expect(response.parsed_body['code']).to eq('ERR_STALE_TURN') if expected == 409
      [response.status, response.body]
    end
  end

  it 'combines a second request arriving while the first model call is in progress' do
    first = deliver('Alterar para dia 16')
    second = nil
    ai('obsolete') { second = deliver('Adicionar apartamento') }
    ai('updated') { |text| expect(text).to include('Alterar para dia 16', 'Adicionar apartamento') }
    callback([first.id, second.id], 200)
    expect(conversation.messages.outgoing.pluck(:content)).to eq(['updated'])
  end

  it 'discards a late answer after human takeover without blocking a new request after explicit return' do
    first = deliver('Camas')
    ai('obsolete') { conversation.bot_handoff! }
    callback([first.id], 409)
    expect(conversation.messages.outgoing).to be_empty
    conversation.return_to_bot!
    first.update!(created_at: 2.minutes.ago)
    second = deliver('Endereço')
    ai('new answer') { |text| expect(text).to eq('Endereço') }
    callback([second.id], 200)
    expect(conversation.messages.outgoing.pluck(:content)).to eq(['new answer'])
  end

  it 'recovers an unattended system reopening through the journal on a new contact message' do
    conversation.open!
    Message.create!(conversation: conversation, inbox: inbox, message_type: :activity,
                    content_attributes: { status_change: { from: 'pending', to: 'open', actor: { type: 'system' } } })
    msg = deliver('Segundo apartamento para o dia 16')
    expect(conversation.reload).to be_pending
    ai('current request')
    callback([msg.id], 200)
    expect(conversation.messages.outgoing.pluck(:content)).to eq(['current request'])
  end

  it 'uses the Processor ADK transfer tool against the service endpoints' do
    python = ENV.fetch('SOFIA_QA_PYTHON')
    processor = ENV.fetch('SOFIA_QA_PROCESSOR')
    agent = User.create!(name: 'QA', email: "qa-#{SecureRandom.hex(4)}@example.com")
    token = SecureRandom.hex(32)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('EVOAI_CRM_API_TOKEN').and_return(token)
    script = <<~PY
      import asyncio, sys
      import runpy
      runpy.run_path("tests/conftest.py")
      from src.services.adk.tools.evo_crm.transfer_to_human import create_transfer_to_human_tool
      result = asyncio.run(create_transfer_to_human_tool().func(conversation_id=sys.argv[1], assignee_id=sys.argv[2]))
      assert result.get("terminal_handoff") and result["status"] == "success"
    PY
    pid = Process.spawn({ 'EVO_AI_CRM_URL' => @url, 'EVOAI_CRM_API_TOKEN' => token,
                          'POSTGRES_CONNECTION_STRING' => 'postgresql://test@127.0.0.1:1/test', 'NO_PROXY' => '127.0.0.1', 'PYTHONPATH' => processor },
                        python, '-c', script, conversation.id, agent.id, chdir: processor, out: File::NULL)
    %w[assignments toggle_status].each do |action|
      path = "/api/v1/conversations/#{conversation.id}/#{action}"
      exchange(path) do |payload, headers|
        post path, params: payload, headers: { 'X-Service-Token' => headers.fetch('x-service-token') }, as: :json
        expect(response.status).to eq(200)
        [response.status, response.body]
      end
    end
    result = Process.wait2(pid).last
    pid = nil
    expect(result).to be_success
    expect(conversation.reload).to be_open
    expect(conversation.assignee_id).to eq(agent.id)
    expect(conversation.messages.outgoing).to be_empty
  ensure
    if pid && !Process.waitpid(pid, Process::WNOHANG)
      Process.kill('TERM', pid)
      Process.wait(pid)
    end
  end
end
