module ConfigTest
  class ResendTestService
    def call
      api_key = GlobalConfigService.load('RESEND_API_SECRET', ENV.fetch('RESEND_API_KEY', nil))
      return { success: false, message: 'Resend API key not configured' } if api_key.blank?

      # Probe only this credential, without changing Resend.api_key for concurrent deliveries.
      response = HTTParty.get('https://api.resend.com/domains',
                              headers: { 'Authorization' => "Bearer #{api_key}" },
                              timeout: 10, follow_redirects: false)
      return { success: false, message: "Resend API error: HTTP #{response.code}" } unless response.success?

      { success: true, message: 'Resend API connection successful' }
    rescue StandardError
      { success: false, message: 'Resend connection failed' }
    end
  end
end
