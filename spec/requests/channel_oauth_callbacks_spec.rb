# frozen_string_literal: true

begin
  require 'rails_helper'
rescue LoadError
  RSpec.describe 'Channel OAuth callbacks' do
    it 'has spec scaffold ready' do
      skip 'rails_helper is not available in this workspace snapshot'
    end
  end
end

return unless defined?(Rails)

RSpec.describe 'Channel OAuth callback routing', type: :request do
  frontend = 'https://app.example.test'
  service_token = 'spec-oauth-service-token'

  around do |example|
    previous_frontend_url = ENV.fetch('FRONTEND_URL', nil)
    previous_service_token = ENV.fetch('EVOAI_CRM_API_TOKEN', nil)
    ENV['FRONTEND_URL'] = frontend
    ENV['EVOAI_CRM_API_TOKEN'] = service_token
    example.run
  ensure
    previous_frontend_url.nil? ? ENV.delete('FRONTEND_URL') : ENV['FRONTEND_URL'] = previous_frontend_url
    previous_service_token.nil? ? ENV.delete('EVOAI_CRM_API_TOKEN') : ENV['EVOAI_CRM_API_TOKEN'] = previous_service_token
  end

  it 'redirects the WhatsApp error callback to the frontend' do
    get '/whatsapp/callback', params: { error: 'access_denied', error_description: 'user cancelled' }

    expect(response).to have_http_status(:found)
    expect(response.location).to start_with("#{frontend}/app/settings/inboxes/new/whatsapp")
    expect(response.location).to include('error_type=access_denied')
  end

  it 'keeps the legacy Instagram GET callback out of the CRM backend' do
    get '/instagram/callback', params: { error: 'access_denied', error_description: 'user cancelled' }

    expect(response).to have_http_status(:not_found)
  end

  it 'keeps the legacy Twitter GET callback out of the CRM backend' do
    get '/twitter/callback', params: { denied: '1' }

    expect(response).to have_http_status(:not_found)
  end

  it 'redirects successful WhatsApp callbacks with code and state' do
    get '/whatsapp/callback', params: { code: 'auth-code', state: 'st-123' }

    expect(response).to have_http_status(:found)
    expect(response.location).to start_with("#{frontend}/app/settings/inboxes/new/whatsapp")
    expect(response.location).to include('code=auth-code')
    expect(response.location).to include('state=st-123')
  end

  it 'drops blank query params and avoids double slashes for a trailing-slash frontend URL' do
    ENV['FRONTEND_URL'] = "#{frontend}/"

    get '/whatsapp/callback', params: { code: 'auth-code' }

    expect(response).to have_http_status(:found)
    expect(response.location).to start_with("#{frontend}/app/settings/inboxes/new/whatsapp")
    expect(response.location).not_to include("#{frontend}//app")
    expect(response.location).not_to include('state=')
  end

  it 'rejects an Instagram callback without state' do
    post '/api/v1/instagram/callback',
         params: { code: 'oauth-code' },
         headers: { 'X-Service-Token' => service_token },
         as: :json

    expect(response).to have_http_status(:bad_request)
    expect(response.parsed_body['error']).to eq('Missing code or state')
  end

  it 'rejects an Instagram callback with an invalid state token' do
    post '/api/v1/instagram/callback',
         params: { code: 'oauth-code', state: 'invalid-state' },
         headers: { 'X-Service-Token' => service_token },
         as: :json

    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body['error']).to eq('Invalid or expired state token')
  end
end
