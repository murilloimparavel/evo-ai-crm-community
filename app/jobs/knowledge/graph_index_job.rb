class Knowledge::GraphIndexJob < ApplicationJob
  queue_as :low

  MAX_TRANSIENT_ATTEMPTS = 3

  def perform(entry_id, transient_attempt = 0)
    Knowledge::GraphIndexer.call(entry_id)
  rescue Knowledge::GraphExtractor::Error => e
    schedule_transient_retry(entry_id, transient_attempt) if e.transient?
    Rails.logger.warn("Knowledge graph extraction failed (#{e.code})")
  rescue StandardError => e
    Rails.logger.warn("Knowledge graph indexing failed (#{e.class})")
  end

  private

  def schedule_transient_retry(entry_id, attempt)
    return if attempt >= MAX_TRANSIENT_ATTEMPTS

    delay = [30.seconds * (attempt + 1), 5.minutes].min
    self.class.set(wait: delay).perform_later(entry_id, attempt + 1)
  end
end
