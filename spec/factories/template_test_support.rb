FactoryBot.define do
  factory :user do
    sequence(:email) { |n| "user-#{n}@example.com" }
    sequence(:name) { |n| "Test User #{n}" }
  end

  factory :channel_widget, class: 'Channel::WebWidget' do
    website_url { 'https://example.com' }
    widget_color { '#1f93ff' }
  end

  factory :inbox do
    sequence(:name) { |n| "Test Inbox #{n}" }
    association :channel, factory: :channel_widget
  end

  factory :contact do
    sequence(:name) { |n| "Test Contact #{n}" }
    sequence(:email) { |n| "contact-#{n}@example.com" }
  end

  factory :contact_inbox do
    association :contact
    association :inbox
    sequence(:source_id) { |n| "test-source-#{n}" }
  end

  factory :conversation do
    association :inbox
    association :contact
    association :contact_inbox
  end

  factory :message do
    association :conversation
    inbox { conversation.inbox }
    sender { conversation.contact }
    message_type { :incoming }
    content { 'Test message' }
  end

  factory :pipeline do
    sequence(:name) { |n| "Test Pipeline #{n}" }
    association :created_by, factory: :user
  end

  factory :pipeline_stage do
    association :pipeline
    sequence(:name) { |n| "Test Stage #{n}" }
    sequence(:position) { |n| n }
    color { '#1f93ff' }
  end

  factory :pipeline_item do
    association :pipeline
    association :pipeline_stage
    association :conversation
  end
end
