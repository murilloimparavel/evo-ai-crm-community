require 'time'

class Public::Api::V1::Inboxes::MessagesController < Public::Api::V1::InboxesController
  STAYS_BRIDGE_MAX_ATTACHMENT_BYTES = 90 * 1024 * 1024

  before_action :authenticate_stays_bridge!, only: [:import]
  before_action :set_message, only: [:update]

  def index
    @messages = @conversation.nil? ? [] : message_finder.perform
  end

  def create
    @message = @conversation.messages.new(message_params)
    build_attachment
    @message.save!
  end

  # Imports a message already exchanged by an external channel. source_id is
  # the idempotency key, so a bridge can safely reconcile a timed-out POST.
  def import
    return render json: { error: 'Conversation not found' }, status: :not_found if @conversation.nil?

    unless valid_import_params?
      return render json: { error: 'content, source_id, message_type and external_created_at are required' },
                    status: :unprocessable_entity
    end

    @message = @conversation.with_lock do
      raise ActionController::BadRequest, 'Invalid Stays binding' unless stays_bridge_authorized? && valid_stays_binding?

      Conversation.no_touching { persist_import_message }
    end
    render json: serialized_import_message, status: :ok
  rescue ActiveRecord::RecordInvalid => e
    render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
  end

  def update
    render json: { error: 'You cannot update the CSAT survey after 14 days' }, status: :unprocessable_entity and return if check_csat_locked

    @message.update!(message_update_params)
  rescue StandardError => e
    render json: { error: @contact.errors, message: e.message }.to_json, status: :internal_server_error
  end

  private

  def persist_import_message
    message = @conversation.messages.find_by(source_id: import_params[:source_id]) || @conversation.messages.new(import_message_params)
    unless message.imported? && message.message_type == import_params[:message_type] && !message.private?
      raise ActionController::BadRequest, 'Conflicting Stays replay'
    end

    message.stays_bridge_import = true
    refresh_import_content_notice(message)
    import_attachments(message)
    message.save! if message.new_record? || message.changed? || message.attachments.any?(&:new_record?)
    message
  end

  def import_attachments(message)
    files = Array(params[:attachments])
    ids = Array(params[:attachment_ids])
    validate_attachment_ids!(files, ids)
    seen = Array(message.external_source_ids&.dig('stays_attachment_ids'))
    files.zip(ids).each { |file, id| attach_import_file(message, file, id, seen) }
    message.external_source_ids = (message.external_source_ids || {}).merge('stays_attachment_ids' => seen) if files.any?
  end

  def validate_attachment_ids!(files, ids)
    raise ActionController::BadRequest, 'Invalid Stays attachment metadata' unless valid_attachment_metadata?(files, ids)

    validate_attachment_count!(files)
    validate_attachment_size!(files)
  end

  def valid_attachment_metadata?(files, ids)
    upload_methods = %i[size content_type original_filename]
    return false unless files.all? do |file|
      upload_methods.all? { |method| file.respond_to?(method) }
    end

    files.size == ids.size && ids.none?(&:blank?) && ids.uniq.size == ids.size
  end

  def validate_attachment_count!(files)
    return unless files.size > Message::NUMBER_OF_PERMITTED_ATTACHMENTS

    raise ActionController::BadRequest, 'Too many Stays attachments'
  end

  def validate_attachment_size!(files)
    return unless files.sum { |file| file.size.to_i } > STAYS_BRIDGE_MAX_ATTACHMENT_BYTES

    raise ActionController::BadRequest, 'Stays attachments exceed maximum size'
  end

  def refresh_import_content_notice(message)
    attributes = (message.content_attributes || {}).with_indifferent_access
    return unless attributes['stays_bridge_attachment_notice'] == true
    return if attachment_notice_requested?

    message.content = import_params[:content].to_s
    message.content_attributes = attributes.except('stays_bridge_attachment_notice')
  end

  def attach_import_file(message, file, id, seen)
    return if seen.include?(id)

    message.attachments.new(file_type: helpers.file_type(file.content_type), file: file)
    seen << id
  end

  def build_attachment
    return if params[:attachments].blank?

    params[:attachments].each do |uploaded_attachment|
      @message.attachments.new(
        file_type: helpers.file_type(uploaded_attachment&.content_type),
        file: uploaded_attachment
      )
    end
  end

  def message_finder
    @message_finder ||= MessageFinder.new(
      @conversation,
      filter_internal_messages: true,
      before: params[:before]
    )
  end

  def message_update_params
    params.permit(submitted_values: [:name, :title, :value, { csat_survey_response: [:feedback_message, :rating] }])
  end

  def set_message
    @message = @conversation.messages.find(params[:id])
  end

  def message_params
    permitted = params.permit(:content, :echo_id)
    {
      sender: @contact_inbox.contact,
      content: permitted[:content],
      inbox_id: @conversation.inbox_id,
      echo_id: permitted[:echo_id],
      message_type: :incoming
    }
  end

  def import_message_params
    content_attributes = { external_created_at: import_params[:external_created_at] }
    content_attributes[:stays_bridge_attachment_notice] = true if attachment_notice_requested?

    {
      sender: import_params[:message_type] == 'incoming' ? @contact_inbox.contact : nil,
      content: import_params[:content],
      inbox_id: @conversation.inbox_id,
      message_type: import_params[:message_type],
      source_id: import_params[:source_id],
      source: :imported,
      content_attributes: content_attributes,
      created_at: parsed_external_created_at
    }
  end

  def import_params
    @import_params ||= params.permit(:content, :source_id, :message_type, :external_created_at, :attachment_notice, :stays_author_role)
  end

  def attachment_notice_requested?
    ActiveModel::Type::Boolean.new.cast(import_params[:attachment_notice])
  end

  # The contact is derived from the authenticated conversation, never from sender params.
  def valid_stays_binding?
    attrs = @conversation.custom_attributes
    channel = attrs['stays_channel']
    thread = attrs['stays_thread_id']
    return false unless thread.is_a?(String) && thread.present?

    binding = @contact_inbox.lock!
    source = "stays-#{channel}-#{Digest::SHA256.hexdigest([channel, thread].join("\0"))[0, 32]}"
    binding.source_id == source && attrs['stays_contact_source_id'] == source &&
      binding.id == @conversation.contact_inbox_id && binding.contact_id == @conversation.contact_id &&
      binding.inbox_id == @conversation.inbox_id && binding.inbox_id == @inbox_channel.inbox.id &&
      import_params[:source_id].to_s.match?(/\Astays:#{Regexp.escape(channel)}:[a-f0-9]{64}\z/)
  end

  def valid_import_params?
    expected_role = import_params[:message_type] == 'incoming' ? 'guest' : 'agency'
    return false if params.key?(:stays_author_role) && import_params[:stays_author_role] != expected_role


    import_params[:content].present? && import_params[:source_id].present? &&
      %w[incoming outgoing].include?(import_params[:message_type]) && parsed_external_created_at.present?
  rescue ArgumentError, TypeError
    false
  end

  def parsed_external_created_at
    @parsed_external_created_at ||= Time.iso8601(import_params[:external_created_at].to_s)
  end

  def authenticate_stays_bridge!
    return render json: { error: 'Conversation not found' }, status: :not_found if @conversation.nil?
    return if stays_bridge_authorized?

    render json: { error: 'Unauthorized' }, status: :unauthorized
  end

  def stays_bridge_authorized?
    attributes = @conversation.custom_attributes || {}
    channel = attributes['stays_channel'] || attributes[:stays_channel]
    managed = attributes['stays_bridge_managed'] || attributes[:stays_bridge_managed]
    env_key = stays_bridge_token_env_key(channel)
    expected = env_key && ENV[env_key].to_s
    provided = request.headers['X-Stays-Bridge-Token'].to_s
    managed == true && expected.present? && secure_token_match?(expected, provided)
  end

  def stays_bridge_token_env_key(channel)
    {
      'airbnb' => 'STAYS_BRIDGE_AIRBNB_IMPORT_TOKEN',
      'bookingcom' => 'STAYS_BRIDGE_BOOKINGCOM_IMPORT_TOKEN',
      'expedia' => 'STAYS_BRIDGE_EXPEDIA_IMPORT_TOKEN'
    }[channel]
  end

  def secure_token_match?(expected, provided)
    expected.bytesize == provided.bytesize && ActiveSupport::SecurityUtils.secure_compare(expected, provided)
  end

  def serialized_import_message
    {
      id: @message.id,
      content: @message.content,
      message_type: @message.message_type,
      source_id: @message.source_id,
      external_created_at: @message.external_created_at,
      conversation_id: @conversation.display_id,
      created_at: @message.created_at
    }
  end

  def check_csat_locked
    (Time.zone.now.to_date - @message.created_at.to_date).to_i > 14 and @message.content_type == 'input_csat'
  end
end
