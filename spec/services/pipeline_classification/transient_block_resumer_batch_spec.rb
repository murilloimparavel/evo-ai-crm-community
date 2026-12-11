require 'rails_helper'

RSpec.describe PipelineClassification::TransientBlockResumer do
  it 'processes at most one hundred eligible rows per call and resumes with the next batch' do # rubocop:disable RSpec/ExampleLength
    travel_to(Time.current.change(usec: 0))
    InstallationConfig.create!(name: 'PIPELINE_CLASSIFICATION_SETTINGS',
                               value: { 'online_enabled' => true, 'privacy_reviewed' => true, 'language_validated' => true,
                                        'billing_ceiling_verified' => true, 'automatic_moves_enabled' => true,
                                        'retention_days' => 30, 'max_attempt_cost_usd' => 0.01,
                                        'budget_timezone' => 'UTC', 'daily_usd' => 1.0, 'daily_conversations' => 200 })
    user = User.create!(name: 'Synthetic operator', email: "batch-#{SecureRandom.hex(5)}@example.test")
    channel = Channel::WebWidget.create!(website_url: 'https://synthetic.example.test')
    inbox = Inbox.create!(name: 'Batch', channel: channel, enable_auto_assignment: false)
    pipeline = Pipeline.create!(name: "Batch #{SecureRandom.hex(5)}", created_by: user)
    stage = PipelineStage.create!(pipeline: pipeline, name: 'Considering', position: 1)
    profile = PipelineClassification::Catalog::DEFAULT_PROFILE.deep_dup.merge(
      'purpose' => 'Classify customer intent', 'enabled' => true, 'mode' => 'observe', 'inbox_ids' => [inbox.id]
    )
    pipeline.update!(config: { 'classification' => profile })
    stage.update!(classification_profile: PipelineClassification::Catalog::DEFAULT_STAGE.deep_dup.merge(
      'classification_enabled' => true, 'definition' => 'Customer is considering options'
    ))
    PipelineClassification::Editor.new(pipeline: pipeline, actor: user)
                                  .publish!(expected_hash: PipelineClassification::Catalog.new(pipeline).hash)

    rows = Array.new(101) do |index|
      contact = Contact.create!(name: "Customer #{index}", email: "batch-#{index}-#{SecureRandom.hex(3)}@example.test")
      binding = ContactInbox.create!(contact: contact, inbox: inbox, source_id: SecureRandom.hex(5))
      conversation = Conversation.create!(inbox: inbox, contact: contact, contact_inbox: binding, status: :pending)
      PipelineItem.create!(pipeline: pipeline, pipeline_stage: stage, conversation: conversation)
      message = conversation.messages.create!(inbox: inbox, message_type: :incoming, content: 'Show me options')
      PipelineClassification::Lifecycle.incoming!(conversation: conversation, message: message)
      state = PipelineClassificationState.find_by!(pipeline: pipeline, conversation: conversation)
      row = PipelineClassification::DebouncedClassifier.new(state: state, generation: state.generation,
                                                            now: state.due_at + 0.01).call
      row.update!(status: 'blocked', reason: 'provider_circuit_open')
      row
    end

    described_class.call(now: Time.current)
    expect(rows.filter_map { |row| PipelineClassification::Evaluator.new(result: row).send(:invalid_reason) }).to be_empty
    expect(rows.count { |row| row.reload.status == 'reserved' }).to eq(100)
    expect(rows.count { |row| row.reload.status == 'blocked' }).to eq(1)

    described_class.call(now: Time.current)
    expect(rows.count { |row| row.reload.status == 'reserved' }).to eq(101)
  ensure
    travel_back
  end
end
