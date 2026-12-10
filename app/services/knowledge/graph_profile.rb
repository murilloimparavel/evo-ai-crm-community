# frozen_string_literal: true

require 'digest'
require 'uri'

module Knowledge
  # Selects the model and matching credential for graph extraction. Settings
  # stored on a KnowledgeBase contain only provider/model, never endpoint/key.
  class GraphProfile
    ENABLED_ENV = 'KNOWLEDGE_GRAPH_ETL_ENABLED'
    BASE_URL_ENV = 'KNOWLEDGE_GRAPH_LLM_BASE_URL'
    MODEL_ENV = 'KNOWLEDGE_GRAPH_LLM_MODEL'
    API_KEY_ENV = 'KNOWLEDGE_GRAPH_LLM_API_KEY'
    PROFILE_REVISION_ENV = 'KNOWLEDGE_GRAPH_PROFILE_REVISION'
    PROVIDERS = %w[openai openrouter].freeze
    DEFAULT_BASE_URLS = {
      'openai' => 'https://api.openai.com/v1',
      'openrouter' => 'https://openrouter.ai/api/v1'
    }.freeze
    PROFILE_REVISION = 'knowledge-graph-profile-v2'
    MAX_MODEL_CHARACTERS = 200
    MODEL_PATTERN = /\A[^\u0000-\u001f\u007f]{1,200}\z/m

    Profile = Struct.new(:provider, :model, :endpoint, keyword_init: true)

    class Error < StandardError
      attr_reader :code

      def initialize(code, transient: false)
        @code = code
        @transient = transient
        super(code)
      end

      def transient?
        @transient
      end
    end

    class << self
      # Digest-safe identity. Inherited provider configuration changes are
      # represented by an operator-managed revision, avoiding DB/Redis and key
      # reads for every retrieval or article digest.
      def identity(entry)
        base = knowledge_base_for(entry)
        provider = base&.knowledge_graph_provider if base&.respond_to?(:knowledge_graph_provider)
        model = base&.knowledge_graph_model if base&.respond_to?(:knowledge_graph_model)
        identity = if provider.present? || model.present?
                     { provider: provider.to_s, model: model.to_s }
                   elsif legacy_environment_configured?
                     { provider: 'legacy_openai_compatible', model: legacy_model_identity }
                   else
                     { provider: 'inherited', model: 'inherited' }
                   end
        identity.merge(revision: ENV[PROFILE_REVISION_ENV].presence || PROFILE_REVISION)
      end

      # Safe profile metadata for the API settings screen, without endpoint or
      # secret values. This may read the credential registry, unlike identity.
      def metadata
        return legacy_inherited_profile if legacy_environment_configured?
        return nil if legacy_environment_partial?

        credential = Ai::CredentialResolver.resolve(for_consumer: :knowledge_graph_etl)
        return nil unless credential && PROVIDERS.include?(credential.provider)

        model = configured_model(credential.provider)
        { provider: credential.provider, model: model } if model.present?
      rescue StandardError
        nil
      end

      # Resolves a base override exactly, or the inherited provider selected by
      # the credential resolver. It never falls through across providers.
      def resolve(entry)
        base = knowledge_base_for(entry)
        selected_provider = base&.knowledge_graph_provider if base&.respond_to?(:knowledge_graph_provider)
        selected_model = base&.knowledge_graph_model if base&.respond_to?(:knowledge_graph_model)
        overridden = selected_provider.present? || selected_model.present?
        raise Error.new('configuration_invalid') if overridden && (selected_provider.blank? || selected_model.blank?)

        if !overridden && legacy_environment_configured?
          return legacy_environment_profile
        end
        raise Error.new('configuration_missing') if !overridden && legacy_environment_partial?

        provider = selected_provider&.to_s
        if provider
          raise Error.new('configuration_invalid') unless PROVIDERS.include?(provider)
        end
        endpoint = Ai::CredentialResolver.resolve_endpoint(
          for_consumer: :knowledge_graph_etl, provider: provider, account: base&.account_scope,
          allow_legacy_fallback: false
        )
        raise Error.new('configuration_missing') if endpoint&.key.blank?

        provider ||= endpoint.provider
        raise Error.new('configuration_invalid') unless PROVIDERS.include?(provider) && endpoint.provider == provider
        configured_base_url = endpoint.base_url.to_s.strip.sub(%r{/+\z}, '')
        canonical_base_url = DEFAULT_BASE_URLS.fetch(provider)
        raise Error.new('configuration_invalid') if configured_base_url.present? && configured_base_url != canonical_base_url

        model = selected_model&.to_s || configured_model(provider)
        raise Error.new('configuration_missing') if model.blank?
        raise Error.new('configuration_invalid') unless valid_model?(model)

        endpoint = Ai::CredentialResolver::Endpoint.new(
          key: endpoint.key, base_url: endpoint.base_url.presence || DEFAULT_BASE_URLS[provider], provider: provider
        )
        Profile.new(provider: provider, model: model, endpoint: endpoint)
      end

      private

      def knowledge_base_for(entry)
        return entry if defined?(::KnowledgeBase) && entry.is_a?(::KnowledgeBase)

        entry.respond_to?(:knowledge_base) ? entry.knowledge_base : nil
      end

      def configured_model(provider)
        case provider
        when 'openai'
          GlobalConfigService.load('OPENAI_MODEL', 'gpt-4.1-nano').to_s.strip.presence
        when 'openrouter'
          model = GlobalConfigService.load('OPENROUTER_MODEL', '').to_s.strip.presence
          Ai::ModelResolver.resolve(nil, provider: provider, openrouter_model: model)
        end
      end

      def valid_model?(model)
        model.is_a?(String) && model.present? && model.length <= MAX_MODEL_CHARACTERS &&
          !model.match?(/[\u0000-\u001f\u007f]/)
      end

      def legacy_environment_configured?
        ENV[BASE_URL_ENV].present? && ENV[MODEL_ENV].present?
      end

      def legacy_environment_partial?
        [BASE_URL_ENV, MODEL_ENV, API_KEY_ENV].any? { |name| ENV[name].present? } && !legacy_environment_configured?
      end

      def legacy_environment_profile
        model = ENV.fetch(MODEL_ENV)
        raise Error.new('configuration_invalid') unless valid_model?(model)

        endpoint = Ai::CredentialResolver::Endpoint.new(
          key: ENV[API_KEY_ENV], base_url: ENV.fetch(BASE_URL_ENV), provider: 'legacy_openai_compatible'
        )
        Profile.new(provider: 'legacy_openai_compatible', model: model, endpoint: endpoint)
      end

      def legacy_inherited_profile
        { provider: 'legacy_openai_compatible', model: ENV[MODEL_ENV].to_s.strip }
      end

      def legacy_model_identity
        destination = safe_destination_identity(ENV[BASE_URL_ENV])
        "#{ENV[MODEL_ENV].to_s.strip}@#{Digest::SHA256.hexdigest(destination)}"
      end

      def safe_destination_identity(value)
        uri = URI.parse(value.to_s)
        secure_transport = uri.is_a?(URI::HTTPS)
        local_http = uri.is_a?(URI::HTTP) && %w[localhost 127.0.0.1 ::1].include?(uri.host)
        return 'invalid' unless (secure_transport || local_http) && uri.host.present? && uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?

        "#{uri.scheme}://#{uri.host.downcase}:#{uri.port}#{uri.path.to_s.sub(%r{/+\z}, '')}"
      rescue URI::InvalidURIError
        'invalid'
      end
    end
  end
end
