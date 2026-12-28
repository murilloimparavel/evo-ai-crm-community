# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'CRM navigation query budgets', type: :request do
  let(:user) { User.create!(name: 'Agent', email: 'perf@example.test') }
  let(:inbox) { Inbox.create!(name: 'Support', channel: Channel::Api.create!) }
  let(:pipeline) { Pipeline.create!(name: 'Sales', pipeline_type: 'sales', created_by: user) }
  let(:stage) { PipelineStage.create!(pipeline: pipeline, name: 'Lead', position: 1) }

  before do
    identity = { 'user' => { 'email' => user.email, 'role' => { 'key' => 'administrator' } } }
    allow(EvoAuthService).to receive(:new).and_return(instance_double(EvoAuthService, validate_token: identity))
    allow(EvoExtensionPoints::PermissionResolver).to receive(:allowed?).and_return(true)
    allow(RuntimeConfig).to receive(:account).and_return({})
  end

  after { Current.reset }

  def seed_conversation(index)
    contact = Contact.create!(name: "Customer #{index}")
    link = ContactInbox.create!(contact: contact, inbox: inbox, source_id: "customer-#{index}")
    conversation = Conversation.create!(inbox: inbox, contact: contact, contact_inbox: link, assignee: user)
    Message.create!(conversation: conversation, inbox: inbox, sender: contact, message_type: :incoming, content: 'Hello')
    item = PipelineItem.create!(pipeline: pipeline, pipeline_stage: stage, conversation: conversation)
    item.stage_movements.each { |movement| movement.update!(created_at: 5.days.ago) }
    item.stage_movements.create!(to_stage: stage, created_at: 2.days.ago)
  end

  def measure_request(url, params = {})
    queries = []
    record = lambda do |*, event|
      queries << event[:name] unless event[:cached] || %w[SCHEMA TRANSACTION].include?(event[:name])
    end
    seconds = Benchmark.realtime do
      ActiveSupport::Notifications.subscribed(record, 'sql.active_record') do
        get url, params: params, headers: { 'ACCEPT' => 'application/json', 'Authorization' => 'Bearer synthetic' }
      end
    end
    expect(response).to have_http_status(:ok)
    [seconds * 1000, queries]
  end

  def sample(label, &)
    yield # warm Rails and association metadata
    results = Array.new(ENV['CRM_BENCHMARK'] ? 15 : 1, &)
    if ENV['CRM_BENCHMARK']
      ms = results.map(&:first).sort
      puts "#{label} median_ms=#{ms[7].round(2)} p95_ms=#{ms.last.round(2)} queries=#{results.last.last.size}"
    end
    results.map { |_, queries| queries.size }.max
  end

  it 'returns the same sidebar details without a query per contact or stage' do
    sizes = ENV['CRM_BENCHMARK'] ? [20, 100] : [2, 10]
    sizes.last.times { |index| seed_conversation(index) }
    counts = sizes.map do |size|
      count = sample("list-#{size}") do
        measure_request('/api/v1/conversations', status: 'all', page: 1, per_page: size)
      end
      body = response.parsed_body
      expect(body['data'].size).to eq(size)
      expect(body.dig('meta', 'total')).to eq(sizes.last)
      body['data'].each do |row|
        expect(row.dig('contact', 'thumbnail')).to eq('')
        expect(row.dig('assignee', 'id')).to eq(user.id)
        expect(row.dig('last_non_activity_message', 'content')).to eq('Hello')
        expect(row.dig('pipelines', 0, 'stages', 0, 'days_in_current_stage')).to eq(2)
      end
      count
    end
    expect(counts.last).to be <= [40, counts.first + 1].min
  end

  it 'loads actual avatar blobs together and falls back to entered_at without movement history' do
    seed_conversation(1)
    item = PipelineItem.first
    item.stage_movements.delete_all
    item.update!(entered_at: 4.days.ago)
    contact = item.conversation.contact
    File.open(Rails.root.join('spec/fixtures/files/product_image.png')) do |image|
      contact.avatar.attach(io: image, filename: 'avatar.png', content_type: 'image/png')
    end

    measure_request('/api/v1/conversations', status: 'all')
    row = response.parsed_body.fetch('data').first
    expect(row.dig('contact', 'thumbnail')).to include('avatar.png')
    expect(row.dig('pipelines', 0, 'stages', 0, 'days_in_current_stage')).to eq(4)
  end

  it 'retains full stage totals for a board filtered to one conversation' do
    2.times { |i| seed_conversation(i) }
    board = Pipeline.includes(:pipeline_stages, :pipeline_items).find(pipeline.id)
    board.association(:pipeline_items).target = board.pipeline_items.take(1)
    result = PipelineSerializer.serialize(board, include_stages: true, include_items: true)
    expect(result[:item_count]).to eq(2)
    expect(result[:stages].first[:item_count]).to eq(2)
    expect(result[:stages].first[:items].size).to eq(1)
  end

  it 'keeps stage counts and service totals without per-stage queries' do
    3.times do |i|
      board = Pipeline.create!(name: "Board #{i}", pipeline_type: 'sales', created_by: user)
      5.downto(1) do |position|
        column = PipelineStage.create!(pipeline: board, name: "Stage #{position}", position: position)
        next if position == 5

        PipelineItem.create!(pipeline: board, pipeline_stage: column, contact: Contact.create!(name: 'Lead'),
                             custom_fields: { services: [{ name: 'Service', value: position * 10 }] })
      end
    end
    count = sample('pipelines') { measure_request('/api/v1/pipelines') }
    boards = response.parsed_body.fetch('data')
    expect(boards.size).to eq(3)
    boards.each do |board|
      expect(board.values_at('item_count', 'conversations_count')).to eq([4, 4])
      expect(board.dig('services_info', 'total_value')).to eq(100)
      columns = board.fetch('stages')
      expect(columns.pluck('position')).to eq([1, 2, 3, 4, 5])
      expect(columns.pluck('item_count')).to eq([1, 1, 1, 1, 0])
      expect(columns.pluck('total_value')).to eq([10, 20, 30, 40, 0])
    end
    expect(count).to be <= 8
  end

  it 'reuses the schema without caching runtime settings or losing false values' do
    allow(GlobalConfig).to receive(:load_from_cache).with('ENABLE_ACCOUNT_SIGNUP').and_return('true', 'false', nil)
    expect(GlobalConfig.get('ENABLE_ACCOUNT_SIGNUP')['ENABLE_ACCOUNT_SIGNUP']).to be(true)
    expect(ConfigLoader).not_to receive(:new)
    expect(GlobalConfig.get('ENABLE_ACCOUNT_SIGNUP')['ENABLE_ACCOUNT_SIGNUP']).to be(false)
    expect(GlobalConfig.get('ENABLE_ACCOUNT_SIGNUP')['ENABLE_ACCOUNT_SIGNUP']).to be_nil
  end

  it 'measures configuration loading with real settings lookups' do
    allow(Ai::CredentialResolver).to receive(:resolve_endpoint).with(for_consumer: :inbox_assist).and_return(nil)
    sample('global-config') { measure_request('/api/v1/global_config') }
    expect(response.parsed_body).to include('enableAccountSignup', 'hasWhatsappConfig')
  end
end
