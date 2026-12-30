# frozen_string_literal: true

class Webhooks::BotRuntimeController < ActionController::API
  # Rails store may encode the attributes as a JSON string instead of an object.
  DELIVERY_LOOKUP = <<~SQL.squish.freeze
    CASE WHEN (content_attributes #>> '{}') IS JSON OBJECT
         THEN (content_attributes #>> '{}')::json ->> 'runtime_delivery_id' END = ?
  SQL

  class StaleHandoff < StandardError; end
  before_action :validate_secret

  def postback
    conversation = Conversation.find_by(display_id: params[:conversation_display_id])
    return render json: { error: 'Conversation not found' }, status: :not_found unless conversation

    bot = find_active_agent_bot(conversation)
    return render json: { error: 'No active agent bot for this conversation' }, status: :not_found unless bot

    content, media = normalized_content
    return render json: { error: 'Content is required' }, status: :bad_request if content.blank? && media.blank?

    message = postback_message(conversation, bot, content, media)
    render_result(message, conversation)
  rescue StaleHandoff
    render json: { error: 'Turn no longer current', code: 'ERR_STALE_TURN' }, status: :conflict
  rescue KnowledgeRuntime::ResponseProvenance::Denied
    head :forbidden
  end

  private

  # This callback stays inside ResponseProvenance.record!: verify the signed
  # provenance before looking up a previously delivered runtime response.
  def create_runtime_reply(bot, conversation, content, **options)
    delivery_id = params[:runtime_delivery_id].to_s
    # A terminal reply bypasses the regular ownership gate only when its
    # origin can be validated under the conversation lock.
    raise StaleHandoff if options[:force] && (delivery_id.blank? || params[:source_message_ids].blank?)
    raise StaleHandoff if delivery_id.blank? && params.key?(:source_message_ids)
    return AgentBots::MessageCreator.new(bot).create_bot_reply(content, conversation, **options) if delivery_id.blank?
    raise ActionController::BadRequest, 'Invalid runtime delivery ID' if delivery_id.bytesize > 200

    conversation.with_lock do
      existing = conversation.messages.where(sender: bot)
                             .where(DELIVERY_LOOKUP, delivery_id).first
      next existing if existing
      raise StaleHandoff if stale_runtime_reply?(options, bot, conversation)

      attributes = (options[:content_attributes] || {}).merge(runtime_delivery_id: delivery_id)
      message = AgentBots::MessageCreator.new(bot).create_bot_reply(content, conversation, **options, content_attributes: attributes)
      if message && !options[:force] && params[:sofia_queue_recovery] == true && params[:source_message_ids].present? &&
         bot.name == 'sofia_orquestradora_crcn'
        source = conversation.messages.incoming.where(id: params[:source_message_ids]).reorder(created_at: :desc, id: :desc).first!
        AgentBots::SofiaQueueRecoveryJob.set(wait: 30.seconds).perform_later(
          conversation.id, conversation.contact_id, bot.id, source.id.to_s
        )
      end
      message
    end
  end

  def normalized_content
    content = params[:content].to_s
    media = resolve_media(content)
    content = strip_media_urls(content, media) if media.present? && params[:attachments].blank?
    [content, media]
  end

  def postback_message(conversation, bot, content, media)
    content_type = params[:content_type].presence || 'text'
    create_reply = lambda do
      create_runtime_reply(bot, conversation, content, force: params[:force] == true,
                                                       content_type: content_type,
                                                       content_attributes: select_attributes(content_type), media: media)
    end
    if params[:knowledge_provenance].blank?
      raise KnowledgeRuntime::ResponseProvenance::Denied if provenance_required?(bot)

      return create_reply.call
    end

    validate_provenance_postback!(media, content_type)
    KnowledgeRuntime::ResponseProvenance.record!(token: params[:knowledge_provenance], content: content,
                                                 conversation: conversation, bot: bot, &create_reply)
  end

  def provenance_required?(bot)
    return false unless ENV['KNOWLEDGE_RESPONSE_PROVENANCE_REQUIRED'] == 'true'

    roots = ENV.fetch('KNOWLEDGE_RESPONSE_PROVENANCE_REQUIRED_ROOT_IDS', nil)
    return true if roots.nil?

    ids = required_provenance_roots(roots)
    root = AgentBots::SessionSyncAgentResolver.new(bot).call
    raise KnowledgeRuntime::ResponseProvenance::Denied unless root.is_a?(String) && root.match?(KnowledgeRuntime::BindingSet::UUID)

    ids.include?(root.downcase)
  end

  def required_provenance_roots(roots)
    ids = roots.split(',', -1).map { |id| id.strip.downcase }
    raise KnowledgeRuntime::ResponseProvenance::Denied if ids.empty? || ids.length > 100 || ids.uniq.length != ids.length
    raise KnowledgeRuntime::ResponseProvenance::Denied if ids.any? { |id| !id.match?(KnowledgeRuntime::BindingSet::UUID) }

    ids
  end

  def validate_provenance_postback!(media, content_type)
    raise KnowledgeRuntime::ResponseProvenance::Denied unless ENV['KNOWLEDGE_RESPONSE_PROVENANCE_ENABLED'] == 'true' &&
                                                              BotRuntime::Config.secret.to_s.bytesize >= 32 && media.empty? && content_type == 'text'
  end

  def select_attributes(content_type)
    return nil unless content_type == 'input_select' && params[:items].present?

    { items: params[:items].map { |item| { title: item[:title].to_s, value: item[:value].to_s } } }
  end

  def render_result(message, conversation)
    if message
      Rails.logger.info "[BotRuntime::Postback] Message created: #{message.id} conversation=#{conversation.display_id}"
      render json: { status: 'sent' }, status: :ok
    else
      Rails.logger.warn "[BotRuntime::Postback] Message creation failed: conversation=#{conversation.display_id}"
      render json: { error: 'Message creation failed' }, status: :unprocessable_entity
    end
  end

  def stale_source_agent?(agent_bot)
    return false unless params.key?(:source_message_ids)

    params[:source_agent_bot_id].to_s != agent_bot.id.to_s
  end

  def stale_runtime_reply?(options, bot, conversation)
    return false unless params.key?(:source_message_ids)
    return true if stale_source_agent?(bot) || stale_handoff?(conversation)

    binding = conversation.inbox.agent_bot_inbox
    return true unless binding&.active? && binding.agent_bot_id == bot.id
    return false if options[:force] # validated terminal handoff

    binding.processing_block_reason(conversation).present?
  end

  def stale_handoff?(conversation)
    BotRuntime::HandoffStaleness.new(conversation, params).stale?
  end

  VALID_MEDIA_FILE_TYPES = %w[image audio video file].freeze

  # Returns [{ url:, file_type: }] from the structured payload (bot_runtime) or,
  # as a fallback, extracted from the text content (MediaUrlExtractor).
  def resolve_media(content)
    if params[:attachments].present?
      Array(params[:attachments]).filter_map do |att|
        url = att[:url].to_s
        file_type = att[:file_type].to_s
        next if url.blank?
        next unless VALID_MEDIA_FILE_TYPES.include?(file_type) # F6: drop invalid file_type

        { url: url, file_type: file_type }
      end
    else
      AgentBots::MediaUrlExtractor.call(content)[:media]
    end
  end

  # When media came from text extraction, remove those URLs from the text so the
  # link is not duplicated as plain text alongside the rendered media.
  def strip_media_urls(content, _media)
    AgentBots::MediaUrlExtractor.call(content)[:text]
  end

  def validate_secret
    expected_secret = BotRuntime::Config.secret

    # Skip validation when no secret is configured (development/testing)
    return if expected_secret.blank?

    provided_secret = request.headers['X-Bot-Runtime-Secret']
    return if provided_secret == expected_secret

    render json: { error: 'Unauthorized' }, status: :unauthorized
  end

  def find_active_agent_bot(conversation)
    inbox = conversation.inbox
    agent_bot_inbox = inbox.agent_bot_inbox
    return nil unless agent_bot_inbox&.active?

    agent_bot_inbox.agent_bot
  end
end
