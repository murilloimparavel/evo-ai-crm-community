require 'rails_helper'
require 'webmock/rspec'

RSpec.describe ConfigTest::ResendTestService do
  subject { described_class.new.call }

  describe '#call' do
    context 'when API key is not configured' do
      before do
        allow(GlobalConfigService).to receive(:load).with('RESEND_API_SECRET', anything).and_return(nil)
      end

      it 'returns failure' do
        expect(subject).to eq({ success: false, message: 'Resend API key not configured' })
      end
    end

    context 'when API key is blank' do
      before do
        allow(GlobalConfigService).to receive(:load).with('RESEND_API_SECRET', anything).and_return('')
      end

      it 'returns failure' do
        expect(subject).to eq({ success: false, message: 'Resend API key not configured' })
      end
    end

    context 'when API key is valid' do
      before do
        allow(GlobalConfigService).to receive(:load).with('RESEND_API_SECRET', anything).and_return('re_valid_key')

        stub_request(:get, 'https://api.resend.com/domains')
          .with(headers: { 'Authorization' => 'Bearer re_valid_key' })
          .to_return(status: 200, body: '{}')
      end

      it 'returns success' do
        expect(subject).to eq({ success: true, message: 'Resend API connection successful' })
      end
    end

    context 'when API key is invalid' do
      before do
        allow(GlobalConfigService).to receive(:load).with('RESEND_API_SECRET', anything).and_return('re_invalid_key')

        stub_request(:get, 'https://api.resend.com/domains')
          .with(headers: { 'Authorization' => 'Bearer re_invalid_key' })
          .to_return(status: 403, body: '{}')
      end

      it 'returns failure with Resend error' do
        expect(subject[:success]).to be false
        expect(subject[:message]).to include('Resend API error')
      end
    end

    context 'when an unexpected error occurs' do
      before do
        allow(GlobalConfigService).to receive(:load).with('RESEND_API_SECRET', anything).and_return('re_valid_key')
        stub_request(:get, 'https://api.resend.com/domains').to_timeout
      end

      it 'returns failure with generic error' do
        expect(subject[:success]).to be false
        expect(subject[:message]).to include('Resend connection failed')
      end
    end
  end
end
