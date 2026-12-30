# frozen_string_literal: true

require 'rails_helper'

RSpec.describe BotRuntime::DeliverPendingEventJob, type: :job do
  include ActiveJob::TestHelper

  it 'only queues a delivery after the journal transaction commits' do
    id = SecureRandom.uuid
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        expect { described_class.perform_later(id) }.not_to have_enqueued_job(described_class)
      end
    end.to have_enqueued_job(described_class).with(id).once
  end

  it 'never queues a rolled back delivery' do
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        described_class.perform_later(SecureRandom.uuid)
        raise ActiveRecord::Rollback
      end
    end.not_to have_enqueued_job(described_class)
  end
end
