# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Account::ContactsExportJob, type: :job do
  let!(:user) { User.create!(name: 'Export Test User', email: "export-test-#{SecureRandom.hex(4)}@example.com") }

  describe '#perform' do
    it 'renders a CSV attachment addressed only to the requester without delivering it' do
      allow(GlobalConfigService).to receive(:load).and_call_original
      allow(GlobalConfigService).to receive(:load).with('MAILER_TYPE', nil).and_return('smtp')
      csv = "id,name,email\n1,QA,qa@example.test\n"
      message = AdministratorNotifications::AccountNotificationMailer.with({}).contact_export_complete_with_data(csv, user.email).message

      expect(message.to).to eq([user.email])
      expect(message.attachments.map(&:filename)).to eq(['contacts.csv'])
      expect(message.attachments.first.decoded).to eq(csv)
    end

    it 'generates CSV and sends mail' do
      mailer_instance = instance_double(AdministratorNotifications::AccountNotificationMailer)
      mail_message = instance_double(ActionMailer::MessageDelivery)

      allow(AdministratorNotifications::AccountNotificationMailer)
        .to receive(:with).with({}).and_return(mailer_instance)
      allow(mailer_instance)
        .to receive(:contact_export_complete_with_data).and_return(mail_message)
      expect(mail_message).to receive(:deliver_now)

      described_class.perform_now(user.id, %w[id name email], {})

      expect(mailer_instance).to have_received(:contact_export_complete_with_data) do |csv_data, email|
        expect(csv_data).to include('id,name,email')
        expect(email).to eq(user.email)
      end
    end
  end
end
