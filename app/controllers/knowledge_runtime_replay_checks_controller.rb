# frozen_string_literal: true

# Internal pre-delivery validation for a cached, signed response.
class KnowledgeRuntimeReplayChecksController < ActionController::API
  def create
    return head :unauthorized unless authorized_processor?
    return head :unprocessable_entity unless valid_content?

    valid = KnowledgeRuntime::ResponseProvenance.replay_valid?(proof_token: request.headers['X-Knowledge-Executor'].to_s,
                                                               grant_token: request.headers['X-Knowledge-Grant'].to_s,
                                                               content: params[:content])
    response.headers['Cache-Control'] = 'no-store'
    render json: { valid: valid }
  rescue KnowledgeRuntime::ResponseProvenance::Denied
    head :forbidden
  end

  private

  def valid_content?
    params[:content].is_a?(String)
  end

  def authorized_processor?
    secret = ENV.fetch('KNOWLEDGE_RUNTIME_REPLAY_TOKEN', '')
    supplied = request.headers['X-Knowledge-Replay-Token'].to_s
    ENV['KNOWLEDGE_RUNTIME_REPLAY_ENABLED'] == 'true' && secret.bytesize >= 32 &&
      supplied.bytesize == secret.bytesize && ActiveSupport::SecurityUtils.secure_compare(secret, supplied)
  end
end
