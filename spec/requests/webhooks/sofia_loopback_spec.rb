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

  def exchange(expected_path, method = 'POST', timeout: 35)
    Timeout.timeout(timeout) do
      socket = @server.accept
      begin
        expect(socket.gets.split.first(2)).to eq([method, expected_path])
        headers = {}
        while (line = socket.gets) && !line.strip.empty?
          key, value = line.split(':', 2)
          headers[key.downcase] = value.strip
        end
        payload = JSON.parse(socket.read(Integer(headers.fetch('content-length')))) unless method == 'GET'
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
    transfer_twice(:agent)
  end

  it 'routes a payment review once to the configured team despite a supplied user id' do
    transfer_twice(:team)
  end

  it 'keeps Sofia in the shared queue across retries and new customer messages until an explicit return' do
    transfer_twice(:queue)
    expect(conversation.reload).to be_sofia_queue
    expect(conversation.label_list).to contain_exactly('crcn_humano_atendendo')
    msg = Message.create!(conversation: conversation, inbox: inbox, sender: contact, message_type: :incoming, content: 'E o pagamento?')
    BotRuntime::ProcessMessageEventJob.perform_now(BotRuntime::MessageEvent.find_by!(message: msg).id)
    expect(conversation.reload).to be_sofia_queue
    expect(BotRuntime::Delivery.where(message: msg).where.not(delivered_at: nil)).to be_empty
    conversation.return_to_bot!
    expect(conversation.reload).to be_pending
    expect(conversation.additional_attributes).not_to have_key('sofia_queue_since')
    current = deliver('Quero outra reserva')
    ai('Nova reserva')
    callback([current.id], 200)
  end

  it 'checks the current conversation and contact before a scoped queue handoff' do
    transfer_twice(:queue)
    expect(conversation.reload).to be_sofia_queue
  end

  it 'P0 isolates a new live input from a quarantine without a prior resolution' do
    raise 'isolated Redis required' unless ENV.fetch('REDIS_URL').match?(%r{\Aredis://127\.0\.0\.1:\d+/0\z})

    bot.update!(name: 'sofia_orquestradora_crcn')
    redis = Redis.new(url: ENV.fetch('REDIS_URL'))
    cid = Digest::SHA256.digest(conversation.contact_id.to_s).unpack1('Q>') & 0x7FFFFFFFFFFFFFFF
    key = "bot_runtime:durable:v2:#{cid}:#{conversation.display_id}"
    quarantine = 'bot_runtime:durable:v2:quarantine'
    score = 1.minute.ago.to_i * 1000
    frozen = { key: key, quarantine_reason: 'processor_outcome_unknown',
               events: [{ message_id: SecureRandom.uuid, message_content: 'historical' }.to_json] }.to_json
    raise 'fixture collision' unless redis.set(key, frozen, nx: true)

    begin
      redis.zadd(quarantine, score, key)
      incoming = deliver('Dúvida nova')
      ai('Resposta atual') { |text| expect(text).to eq('Dúvida nova') }
      callback([incoming.id], 200)
      expect(conversation.messages.outgoing.pluck(:content)).to eq(['Resposta atual'])
      expect(redis.get(key)).to eq(frozen)
      expect(redis.zscore(quarantine, key)).to eq(score)
    ensure
      redis.zrem(quarantine, key)
      redis.del(key, "#{key}:current", "#{key}:live")
      redis.close
    end
  end

  it 'P0 resumes only the final notice after both processor and CRM outages' do
    bot.update!(name: 'sofia_orquestradora_crcn')
    incoming = deliver('Preciso de ajuda com a hospedagem')
    batches = []
    (6 * (ENV.fetch('AI_CALL_MAX_RETRIES', '2').to_i + 1)).times do
      exchange('/ai', timeout: 45) do |payload, _|
        batches << payload.fetch('params').fetch('message').fetch('messageId')
        [503, { error: { message: 'Session is being processed; retry later' } }.to_json]
      end
    end
    expect(batches.uniq.length).to eq(1)
    path = "/webhooks/bot_runtime/postback/#{conversation.display_id}"
    receipts = []
    4.times do |attempt|
      exchange(path) do |payload, headers|
        receipts << payload.fetch('runtime_delivery_id')
        expect(payload['source_message_ids']).to eq([incoming.id])
        expect(payload['sofia_queue_recovery']).to be(true)
        expect(payload['force']).not_to be(true)
        next [503, '{}'] if attempt < 2

        post path, params: payload, headers: { 'X-Bot-Runtime-Secret' => headers.fetch('x-bot-runtime-secret') }, as: :json
        expect(response.status).to eq(200)
        attempt == 2 ? [503, '{}'] : [200, response.body]
      end
    end
    expect(receipts.uniq.size).to eq(1)
    expect(receipts.first).to start_with('notice:debounce:')
    job = AgentBots::SofiaQueueRecoveryJob
    jobs = job.queue_adapter.enqueued_jobs.select { |j| j[:job] == job && j[:args].first == conversation.id }
    expect(jobs.size).to eq(1)
    2.times { ActiveJob::Base.execute(jobs.first.deep_dup) }
    expect(conversation.reload).to be_sofia_queue
    expect(conversation.messages.outgoing.count).to eq(1)
  end

  it 'recovers a prolonged CRM outage using the same receipt without replaying the model' do
    bot.update!(name: 'sofia_orquestradora_crcn')
    incoming = deliver('Quero falar com um atendente humano agora.')
    processor = ENV.fetch('SOFIA_QA_PROCESSOR')
    exchange('/ai') do |request, _|
      Tempfile.create do |output|
        pid = Process.spawn({ 'EVO_AI_CRM_URL' => @url, 'EVOAI_CRM_API_TOKEN' => SecureRandom.hex(32),
                              'POSTGRES_CONNECTION_STRING' => 'postgresql://test@127.0.0.1:1/test',
                              'NO_PROXY' => '127.0.0.1', 'PYTHONPATH' => processor },
                            ENV.fetch('SOFIA_QA_PYTHON'), 'tests/sofia_loopback_processor.py',
                            conversation.id, contact.id, request.dig('params', 'message', 'parts', 0, 'text'),
                            output.path, chdir: processor, out: File::NULL)
        2.times { exchange("/api/v1/conversations/#{conversation.id}", 'GET') { [503, '{}'] } }
        expect(Process.wait2(pid).last).to be_success
        [200, { jsonrpc: '2.0', id: request['id'], result: { artifacts: JSON.parse(output.read) } }.to_json]
      end
    end

    path = "/webhooks/bot_runtime/postback/#{conversation.display_id}"
    receipts = []
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    6.times do
      exchange(path, timeout: 55) do |payload, _|
        expect(payload['sofia_queue_recovery']).to be(true)
        expect(payload['force']).not_to be(true)
        receipts << payload.fetch('runtime_delivery_id')
        [503, '{}']
      end
    end
    expect(conversation.messages.outgoing).to be_empty
    job = AgentBots::SofiaQueueRecoveryJob
    adapter = job.queue_adapter
    expect(adapter).to be_a(ActiveJob::QueueAdapters::TestAdapter)
    received_at = nil
    2.times do |i|
      exchange(path, timeout: 55) do |payload, headers|
        received_at ||= Time.current
        receipts << payload.fetch('runtime_delivery_id')
        expect(payload['source_message_ids']).to eq([incoming.id])
        post path, params: payload, headers: { 'X-Bot-Runtime-Secret' => headers.fetch('x-bot-runtime-secret') }, as: :json
        expect(response.status).to eq(200)
        i.zero? ? [503, '{}'] : [200, response.body]
      end
    end
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be >= 60
    expect(receipts.uniq.size).to eq(1)
    jobs = adapter.enqueued_jobs.select { |entry| entry[:job] == job && entry[:args].first == conversation.id }
    expect(jobs.size).to eq(1)
    scheduled = jobs.first
    expect(scheduled[:args]).to eq([conversation.id, contact.id, bot.id, incoming.id.to_s])
    expect(scheduled[:at]).to be_within(3).of(received_at.to_f + 30)
    expect(conversation.reload).to be_pending
    2.times { ActiveJob::Base.execute(scheduled.deep_dup) }
    expect(conversation.reload).to be_sofia_queue
    expect(conversation.messages.outgoing.count).to eq(1)
    notice = conversation.messages.outgoing.first.content
    expect(notice).to include('das 9h às 20h')
    expect(notice).not_to match(/sem confirmação|não consegui|entrou na fila|https?:/i)
    expect(conversation.assignee_id).to be_nil
    expect(conversation.team_id).to be_nil
  end

  def transfer_twice(target)
    python = ENV.fetch('SOFIA_QA_PYTHON')
    processor = ENV.fetch('SOFIA_QA_PROCESSOR')
    agent = User.create!(name: 'QA', email: "qa-#{SecureRandom.hex(4)}@example.com")
    inbox.members << agent
    team = Team.create!(name: 'Synthetic support', allow_auto_assign: false)
    team.members << agent
    token = SecureRandom.hex(32)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('EVOAI_CRM_API_TOKEN').and_return(token)
    script = <<~PY
      import asyncio, sys
      from types import SimpleNamespace
      import runpy
      runpy.run_path("tests/conftest.py")
      from src.services.adk.tools.evo_crm.transfer_to_human import create_transfer_to_human_tool
      rules = [{"target_type": "team", "target_id": sys.argv[3], "action": "transfer"}] if sys.argv[3] else []
      ctx = SimpleNamespace(state={"evoai_crm_data": {"conversation_id": sys.argv[1]}})
      from src.services.adk.tool_builder import ToolBuilder
      tools = ToolBuilder().build_tools({"_runtime_agent_name": "subagent_posvenda_crcn", "transfer_to_human": True, "transfer_rules": rules})
      if sys.argv[4] == "queue":
          from src.services.adk.sofia_turn import scope_queue
          root = SimpleNamespace(tools=tools, sub_agents=[])
          meta = {"evoai_crm_data":{"conversation":{"id":sys.argv[1]},"contact":{"id":sys.argv[5]}}}
          assert scope_queue(root, meta, sys.argv[1], sys.argv[5])
          tools = root.tools
      tool = next(t for t in tools if t.name=="transfer_to_human") if sys.argv[4]=="queue" else create_transfer_to_human_tool(rules)
      for _ in range(2):
          result = asyncio.run(tool.func(
              tool_context=ctx, reason="Conferência de pagamento", **({} if sys.argv[4]=="queue" else {"assignee_id":sys.argv[2]})
          ))
          assert result.get("terminal_handoff") and result["status"] == "success"
    PY
    pid = Process.spawn({ 'EVO_AI_CRM_URL' => @url, 'EVOAI_CRM_API_TOKEN' => token,
                          'POSTGRES_CONNECTION_STRING' => 'postgresql://test@127.0.0.1:1/test', 'NO_PROXY' => '127.0.0.1', 'PYTHONPATH' => processor },
                        python, '-c', script, conversation.id, agent.id, (target == :agent ? '' : team.id), target.to_s, contact.id, chdir: processor, out: File::NULL)
    base = "/api/v1/conversations/#{conversation.id}"
    actions = target == :queue ? [nil, 'toggle_status', nil] : [nil, 'assignments', 'toggle_status', nil]
    actions.each do |action|
      path = action ? "#{base}/#{action}" : base
      exchange(path, action ? 'POST' : 'GET') do |payload, headers|
        auth = { 'X-Service-Token' => headers.fetch('x-service-token') }
        if action
          post path, params: payload, headers: auth, as: :json
        else
          get path, headers: auth, as: :json
        end
        expect(response.status).to eq(200)
        [response.status, response.body]
      end
    end
    result = Process.wait2(pid).last
    pid = nil
    expect(result).to be_success
    expect(conversation.reload).to be_open
    if target == :queue
      expect(conversation).to have_attributes(team_id: nil, assignee_id: nil)
    elsif target == :team
      expect(conversation).to have_attributes(team_id: team.id, assignee_id: nil)
    else
      expect(conversation.assignee_id).to eq(agent.id)
    end
    expect(conversation.messages.outgoing).to be_empty
  ensure
    if pid && !Process.waitpid(pid, Process::WNOHANG)
      Process.kill('TERM', pid)
      Process.wait(pid)
    end
  end
end
