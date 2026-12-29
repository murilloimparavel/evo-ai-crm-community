# frozen_string_literal: true

require 'rails_helper'

RSpec.describe AgentBots::SessionSyncRateLimiter do
  around do |example|
    previous = ENV.fetch('SESSION_SYNC_RATE_LIMIT_PER_MINUTE', nil)
    ENV['SESSION_SYNC_RATE_LIMIT_PER_MINUTE'] = '30'
    example.run
  ensure
    previous.nil? ? ENV.delete('SESSION_SYNC_RATE_LIMIT_PER_MINUTE') : ENV['SESSION_SYNC_RATE_LIMIT_PER_MINUTE'] = previous
  end

  it 'paces both job paths through the actual Sidekiq adapter and preserves fractional waits' do
    stub_const('AgentBots::SessionSyncRateLimiter::REDIS_KEY', "qa:sync:#{SecureRandom.hex(12)}")
    freeze_time do
      expect(described_class.acquire_delay).to eq(0)
      expect(described_class.acquire_delay).to eq(2)
      travel 1.5.seconds, with_usec: true
      expect(described_class.acquire_delay).to be_within(0.001).of(0.5)
      travel 0.5.seconds, with_usec: true
      expect(described_class.acquire_delay).to eq(0)
    end
  end

  it 'caps unsafe rates' do
    ENV['SESSION_SYNC_RATE_LIMIT_PER_MINUTE'] = '9999'
    stub_const('AgentBots::SessionSyncRateLimiter::REDIS_KEY', "qa:sync:#{SecureRandom.hex(12)}")
    freeze_time do
      expect(described_class.acquire_delay).to eq(0)
      expect(described_class.acquire_delay).to eq(2)
    end
  end

  it 'defers on invalid settings or an incompatible Redis client' do
    ENV['SESSION_SYNC_RATE_LIMIT_PER_MINUTE'] = 'invalid'
    expect(described_class.acquire_delay).to be_positive
    ENV['SESSION_SYNC_RATE_LIMIT_PER_MINUTE'] = '30'
    allow(Sidekiq).to receive(:redis).and_raise(TypeError)
    expect(described_class.acquire_delay).to be_positive
  end
end
