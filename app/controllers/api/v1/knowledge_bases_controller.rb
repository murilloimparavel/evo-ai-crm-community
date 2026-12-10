class Api::V1::KnowledgeBasesController < Api::V1::BaseController
  require_permissions({ index: 'ai_knowledge.read', show: 'ai_knowledge.read', create: 'ai_knowledge.create',
                        update: 'ai_knowledge.update', archive: 'ai_knowledge.publish', test_retrieval: 'ai_knowledge.read',
                        ingest_source: 'ai_knowledge.create', sources: 'ai_knowledge.read',
                        etl_settings: 'ai_knowledge.read', update_etl_settings: 'ai_knowledge.update' })
  before_action :ensure_user!
  before_action :find_base!, only: %i[show update archive test_retrieval ingest_source sources etl_settings update_etl_settings]

  def index
    bases = scope.order(:name).to_a
    base_ids = bases.map(&:id)
    entry_counts = KnowledgeEntry.where(account_scope: current_scope, knowledge_base_id: base_ids).group(:knowledge_base_id).count
    published_counts = KnowledgeEntry.published.where(account_scope: current_scope, knowledge_base_id: base_ids).group(:knowledge_base_id).count
    data = bases.map do |base|
      representation(base, entries_count: entry_counts.fetch(base.id, 0), published_count: published_counts.fetch(base.id, 0))
    end
    render json: { data: data }
  end

  def show
    render json: { data: representation(@base) }
  end

  def create
    base = nil
    KnowledgeBase.transaction do
      ensure_default_base!
      base = scope.new(base_params.except(:lock_version))
      base.created_by_id = Current.user.id
      base.updated_by_id = Current.user.id
      base.save!
    end
    render json: { data: representation(base) }, status: :created
  end

  def update
    return render json: { error: 'revision_required' }, status: :conflict if params.dig(:knowledge_base, :lock_version).blank?

    @base.assign_attributes(base_params)
    @base.updated_by_id = Current.user.id
    @base.save!
    render json: { data: representation(@base) }
  rescue ActiveRecord::StaleObjectError
    render json: { error: 'revision_conflict' }, status: :conflict
  end

  def test_retrieval
    return render json: { error: 'base_archived' }, status: :unprocessable_entity unless @base.status == 'active'

    query = params[:query].to_s.strip.first(500)
    return render json: { data: [] } if query.blank?

    entries = KnowledgeEntry.search_published(query, limit: 5).where(account_scope: current_scope, knowledge_base_id: @base.id)
    render json: { data: entries.map { |entry| { id: entry.id, title: entry.title, excerpt: entry.body.first(2000), source: entry.source } } }
  end

  def sources
    page = params[:page].to_i
    page = 1 if page < 1
    per_page = params[:per_page].to_i
    per_page = 50 if per_page < 1
    per_page = [per_page, 100].min

    sources = imported_entries
    total_count = sources.count
    data = sources.offset((page - 1) * per_page).limit(per_page)
                   .select(:id, :ingestion_name, :ingestion_type, :status, :created_at, :updated_at)
                   .map { |entry| source_representation(entry) }
    render json: { data: data, meta: { page: page, per_page: per_page, total_count: total_count } }
  end

  def etl_settings
    return render json: { error: 'account_scope_unavailable' }, status: :unprocessable_entity unless graph_settings_scope_supported?

    catalog_available = has_user_permission?(Current.user.id, 'ai_api_keys.read')
    providers = catalog_available ? graph_provider_catalog : []
    render json: { data: graph_settings_representation(@base).merge(providers: providers,
                                                                    catalog_available: catalog_available) }
  rescue GraphModelCatalogUnavailable
    render json: { error: 'model_catalog_unavailable' }, status: :service_unavailable
  end

  def update_etl_settings
    return render json: { error: 'account_scope_unavailable' }, status: :unprocessable_entity unless graph_settings_scope_supported?
    return render json: { error: 'base_archived' }, status: :unprocessable_entity unless @base.status == 'active'
    unless params.key?(:provider) && params.key?(:model)
      return render json: { error: 'provider_model_required' }, status: :unprocessable_entity
    end

    expected_version = integer_param(params[:lock_version])
    return render json: { error: 'revision_required' }, status: :conflict if expected_version.nil?

    provider_value = params[:provider]
    model_value = params[:model]
    unless (provider_value.nil? && model_value.nil?) || (provider_value.is_a?(String) && model_value.is_a?(String))
      return render json: { error: 'invalid_provider_model' }, status: :unprocessable_entity
    end

    provider = provider_value
    model = model_value
    if provider || model
      return render json: { error: 'Forbidden' }, status: :forbidden unless has_user_permission?(Current.user.id, 'ai_api_keys.read')
      return render json: { error: 'invalid_provider_model' }, status: :unprocessable_entity unless provider.present? && model.present?
      return render json: { error: 'invalid_provider_model' }, status: :unprocessable_entity unless %w[openai openrouter].include?(provider)

      models = graph_provider_catalog(provider_filter: provider).find { |item| item[:id] == provider }&.fetch(:models, []) || []
      return render json: { error: 'invalid_provider_model' }, status: :unprocessable_entity unless models.any? { |item| item[:id] == model }
    end

    @base.lock_version = expected_version
    @base.update!(knowledge_graph_provider: provider, knowledge_graph_model: model, updated_by_id: Current.user.id)
    render json: { data: graph_settings_representation(@base) }
  rescue ActiveRecord::StaleObjectError
    render json: { error: 'revision_conflict' }, status: :conflict
  rescue ActiveRecord::RecordInvalid
    render json: { error: 'invalid_provider_model' }, status: :unprocessable_entity
  rescue GraphModelCatalogUnavailable
    render json: { error: 'model_catalog_unavailable' }, status: :service_unavailable
  end

  def ingest_source
    return render json: { error: 'base_archived' }, status: :unprocessable_entity unless @base.status == 'active'

    upload = params[:file]
    return render json: { error: 'file_required' }, status: :unprocessable_entity unless valid_ingestion_upload?(upload)

    extension = File.extname(upload.original_filename).downcase
    ingestion_type = extension.delete('.')
    content = extract_ingestion_content(upload, extension)
    filename = File.basename(upload.original_filename).first(180)
    digest = Digest::SHA256.hexdigest(content)
    entry, created = persist_imported_entry(content, filename, ingestion_type, digest)
    render json: { data: entry.attributes.slice('id', 'title', 'content_type', 'tags', 'source', 'status', 'knowledge_base_id') },
           status: created ? :created : :ok
  rescue Knowledge::DocxIngestor::Error, Knowledge::PdfIngestion::Error => e
    render json: { error: e.code }, status: e.status
  end

  def archive
    return render json: { error: 'Forbidden' }, status: :forbidden unless Current.user.administrator?
    return render json: { error: 'legacy_default_required' }, status: :unprocessable_entity if @base.legacy_default?
    return render json: { error: 'revision_required' }, status: :conflict if params[:lock_version].blank?

    @base.lock_version = params[:lock_version]
    @base.update!(status: 'archived', updated_by_id: Current.user.id)
    render json: { data: representation(@base) }
  rescue ActiveRecord::StaleObjectError
    render json: { error: 'revision_conflict' }, status: :conflict
  end

  private

  def ensure_user!
    render json: { error: 'Forbidden' }, status: :forbidden unless Current.user.is_a?(User) && !service_authenticated?
  end

  def current_scope
    (EvoExtensionPoints::RuntimeContext.current_scope_id.presence || RuntimeConfig.account&.dig('id').presence || 'community').to_s
  end

  def scope
    KnowledgeBase.where(account_scope: current_scope)
  end

  def ensure_default_base!
    defaults = scope.where(legacy_default: true)
    defaults.first || KnowledgeBase.create_or_find_by!(account_scope: current_scope, legacy_default: true) { |base| base.name = 'Geral' }
  rescue ActiveRecord::RecordInvalid
    defaults.first || raise
  end

  def find_base!
    @base = scope.find(params[:id])
  end

  def base_params
    params.require(:knowledge_base).permit(:name, :description, :lock_version)
  end

  def representation(base, entries_count: nil, published_count: nil)
    base.attributes.slice('id', 'name', 'description', 'status', 'legacy_default', 'lock_version', 'created_at', 'updated_at').merge(
      'entries_count' => entries_count || base.knowledge_entries.count,
      'published_count' => published_count || base.knowledge_entries.published.count,
      'can_archive' => Current.user&.administrator? && !base.legacy_default? && base.status == 'active',
      'can_publish_entries' => can_publish_entries?(base)
    )
  end

  def imported_entries
    @base.knowledge_entries.where(ingestion_type: %w[docx pdf]).order(created_at: :desc, id: :desc)
  end

  def source_representation(entry)
    { id: entry.id, name: entry.ingestion_name, status: entry.status, created_at: entry.created_at, updated_at: entry.updated_at,
      source_type: entry.ingestion_type, knowledge_base_id: @base.id }
  end

  def extract_ingestion_content(upload, extension)
    case extension
    when '.docx' then Knowledge::DocxIngestor.call(upload)
    when '.pdf' then Knowledge::PdfIngestion.extract(upload)
    else raise Knowledge::DocxIngestor::Error.new('unsupported_document', :unprocessable_entity)
    end
  end

  def persist_imported_entry(content, filename, ingestion_type, digest)
    @base.with_lock do
      raise Knowledge::DocxIngestor::Error.new('base_archived', :unprocessable_entity) unless @base.status == 'active'

      existing = KnowledgeEntry.find_by(account_scope: current_scope, knowledge_base_id: @base.id,
                                        ingestion_type: ingestion_type, ingestion_digest: digest)
      return [existing, false] if existing

      entry = KnowledgeEntry.create!(account_scope: current_scope, knowledge_base: @base,
                                     title: filename.sub(/\.[^.]+\z/, '').presence || 'Documento',
                                     body: content, content_type: 'company', source: filename, status: 'draft',
                                     ingestion_type: ingestion_type, ingestion_name: filename, ingestion_digest: digest,
                                     created_by_id: Current.user.id, updated_by_id: Current.user.id)
      [entry, true]
    end
  end

  def valid_ingestion_upload?(upload)
    upload.respond_to?(:read) && upload.respond_to?(:original_filename)
  end

  def can_publish_entries?(base)
    Current.user&.administrator? && has_user_permission?(Current.user.id, 'ai_knowledge.publish') && base.status == 'active'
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
    failures = 0
    providers = (provider_filter ? [provider_filter] : %w[openai openrouter]).filter_map do |provider|
      credential = Ai::CredentialResolver.resolve(for_consumer: :knowledge_graph_etl,
                                                  account: current_scope, provider: provider)
      next unless credential && canonical_model_catalog_endpoint?(credential)

      data = EvoAiCoreService.list_api_key_models(credential.id, request.headers)
      models = normalized_graph_models(data, provider)
      next if models.empty?

      { id: provider, label: provider == 'openai' ? 'OpenAI' : 'OpenRouter', models: models }
    rescue StandardError => e
      Rails.logger.warn("Knowledge graph model catalog unavailable for #{provider} (#{e.class})")
      failures += 1
      nil
    end
    raise GraphModelCatalogUnavailable if providers.empty? && failures.positive?

    providers
  end

  def canonical_model_catalog_endpoint?(credential)
    provider = credential.provider
    configured = credential.base_url.to_s.strip.sub(%r{/+\z}, '')
    canonical = case provider
                when 'openai' then 'https://api.openai.com/v1'
                when 'openrouter' then Ai::CredentialResolver::PROVIDER_DEFAULT_BASE_URLS.fetch('openrouter')
                end
    configured.blank? || configured == canonical
  end

  def normalized_graph_models(response, provider)
    rows = if response.is_a?(Array)
             response
           elsif response.is_a?(Hash)
             response[:models] || response['models'] || response[:data] || response['data'] || []
           else
             []
           end
    return [] unless rows.is_a?(Array)

    rows.filter_map do |row|
      next unless row.is_a?(Hash)

      raw_id = row[:value] || row['value'] || row[:id] || row['id']
      prefix = "#{provider}/"
      value = raw_id.to_s.strip
      next unless value.start_with?(prefix)

      id = value.delete_prefix(prefix)
      next unless id.match?(Knowledge::GraphProfile::MODEL_PATTERN)

      label = (row[:label] || row['label'] || row[:name] || row['name'] || id).to_s.first(200)
      { id: id, label: label }
    end.uniq { |row| row[:id] }
  end

  def integer_param(value)
    Integer(value.to_s, 10)
  rescue ArgumentError, TypeError
    nil
  end

  class GraphModelCatalogUnavailable < StandardError; end
end
