# frozen_string_literal: true

module Knowledge
  class GraphModelCatalog
    class Unavailable < StandardError; end

    PROVIDERS = %w[openai openrouter].freeze

    def initialize(account_scope:, headers:)
      @account_scope = account_scope
      @headers = headers
    end

    def call(provider_filter: nil)
      failures = 0
      providers = (provider_filter ? [provider_filter] : PROVIDERS).filter_map do |provider|
        provider_catalog(provider)
      rescue StandardError => e
        Rails.logger.warn("Knowledge graph model catalog unavailable for #{provider} (#{e.class})")
        failures += 1
        nil
      end
      raise Unavailable if providers.empty? && failures.positive?

      providers
    end

    private

    def provider_catalog(provider)
      credential = Ai::CredentialResolver.resolve(for_consumer: :knowledge_graph_etl,
                                                  account: @account_scope, provider: provider)
      return unless credential && canonical_endpoint?(credential)

      data = EvoAiCoreService.list_api_key_models(credential.id, @headers)
      models = normalized_models(data, provider)
      return if models.empty?

      { id: provider, label: provider == 'openai' ? 'OpenAI' : 'OpenRouter', models: models }
    end

    def canonical_endpoint?(credential)
      configured = credential.base_url.to_s.strip.sub(%r{/+z}, '')
      canonical = case credential.provider
                  when 'openai' then 'https://api.openai.com/v1'
                  when 'openrouter' then Ai::CredentialResolver::PROVIDER_DEFAULT_BASE_URLS.fetch('openrouter')
                  end
      configured.blank? || configured == canonical
    end

    def normalized_models(response, provider)
      rows = model_rows(response)
      return [] unless rows.is_a?(Array)

      rows.filter_map { |row| normalize_model(row, provider) }.uniq { |row| row[:id] }
    end

    def model_rows(response)
      return response if response.is_a?(Array)
      return [] unless response.is_a?(Hash)

      response[:models] || response['models'] || response[:data] || response['data'] || []
    end

    def first_value(row, *keys)
      keys.flat_map { |key| [row[key], row[key.to_s]] }.find(&:itself)
    end

    def normalize_model(row, provider)
      return unless row.is_a?(Hash)

      raw_id = first_value(row, :value, :id)
      prefix = "#{provider}/"
      value = raw_id.to_s.strip
      return unless value.start_with?(prefix)

      id = value.delete_prefix(prefix)
      return unless id.match?(Knowledge::GraphProfile::MODEL_PATTERN)

      label = (first_value(row, :label, :name) || id).to_s.first(200)
      { id: id, label: label }
    end
  end
end
