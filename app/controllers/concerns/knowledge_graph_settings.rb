# frozen_string_literal: true

module KnowledgeGraphSettings
  extend ActiveSupport::Concern

  included do
    before_action :find_graph_base!, only: %i[etl_settings update_etl_settings]
  end

  def etl_settings
    return render json: { error: 'account_scope_unavailable' }, status: :unprocessable_entity unless graph_settings_scope_supported?

    catalog_available = has_user_permission?(Current.user.id, 'ai_api_keys.read')
    providers = catalog_available ? graph_provider_catalog : []
    render json: { data: graph_settings_representation(@base).merge(providers: providers,
                                                                    catalog_available: catalog_available) }
  rescue Knowledge::GraphModelCatalog::Unavailable
    render json: { error: 'model_catalog_unavailable' }, status: :service_unavailable
  end

  def update_etl_settings
    availability_error = graph_settings_availability_error
    return render json: { error: availability_error }, status: :unprocessable_entity if availability_error
    return render json: { error: 'provider_model_required' }, status: :unprocessable_entity unless %i[provider model].all? { |key| params.key?(key) }

    expected_version = integer_param(params[:lock_version])
    return render json: { error: 'revision_required' }, status: :conflict if expected_version.nil?

    provider, model = params.values_at(:provider, :model)
    error, status = etl_selection_error(provider, model)
    return render json: { error: error }, status: status if error

    save_etl_profile!(provider, model, expected_version)
    render json: { data: graph_settings_representation(@base) }
  rescue ActiveRecord::StaleObjectError
    render json: { error: 'revision_conflict' }, status: :conflict
  rescue ActiveRecord::RecordInvalid
    render json: { error: 'invalid_provider_model' }, status: :unprocessable_entity
  rescue Knowledge::GraphModelCatalog::Unavailable
    render json: { error: 'model_catalog_unavailable' }, status: :service_unavailable
  end

  private

  def find_graph_base!
    find_base!
  end

  def graph_settings_availability_error
    return 'account_scope_unavailable' unless graph_settings_scope_supported?
    return 'base_archived' unless @base.status == 'active'

    nil
  end

  def save_etl_profile!(provider, model, version)
    @base.lock_version = version
    @base.update!(knowledge_graph_provider: provider, knowledge_graph_model: model, updated_by_id: Current.user.id)
  end

  def etl_selection_error(provider, model)
    return ['invalid_provider_model', :unprocessable_entity] unless matching_selection_types?(provider, model)
    return [nil, nil] if provider.nil?

    return ['Forbidden', :forbidden] unless has_user_permission?(Current.user.id, 'ai_api_keys.read')
    return ['invalid_provider_model', :unprocessable_entity] unless valid_etl_selection?(provider, model)

    [nil, nil]
  end

  def matching_selection_types?(provider, model)
    (provider.nil? && model.nil?) || (provider.is_a?(String) && model.is_a?(String))
  end

  def valid_etl_selection?(provider, model)
    return false if [provider, model].any?(&:blank?) || %w[openai openrouter].exclude?(provider)

    providers = graph_provider_catalog(provider_filter: provider)
    providers.flat_map { |item| item.fetch(:models) }.any? { |item| item[:id] == model }
  end

  def graph_settings_representation(base)
    inherited = Knowledge::GraphExtractor.inherited_profile
    { provider: base.knowledge_graph_provider, model: base.knowledge_graph_model,
      inherited: inherited&.slice(:provider, :model), lock_version: base.lock_version }
  end

  def graph_settings_scope_supported?
    extension_scope = %i[runtime_context_current_id runtime_context_with_scope].any? do |hook|
      EvoExtensionPoints.impl_for(hook)
    end
    runtime_scope = RuntimeConfig.account&.dig('id').presence || 'community'
    !extension_scope && current_scope == runtime_scope.to_s
  end

  def graph_provider_catalog(provider_filter: nil)
    Knowledge::GraphModelCatalog.new(account_scope: current_scope, headers: request.headers).call(provider_filter: provider_filter)
  end

  def integer_param(value)
    Integer(value.to_s, 10)
  rescue ArgumentError, TypeError
    nil
  end
end
