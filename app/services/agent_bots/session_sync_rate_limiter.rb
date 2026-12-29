module AgentBots
  class SessionSyncRateLimiter
    REDIS_KEY = 'agent_bots:session_sync:token_bucket:v1'.freeze
    TOKEN_BUCKET_SCRIPT = <<~LUA.freeze
      local now = tonumber(ARGV[1])
      local refill_per_second = tonumber(ARGV[2])
      local capacity = tonumber(ARGV[3])
      local ttl = tonumber(ARGV[4])
      local state = redis.call('HMGET', KEYS[1], 'tokens', 'updated_at')
      local tokens = tonumber(state[1]) or capacity
      local updated_at = tonumber(state[2]) or now

      tokens = math.min(capacity, tokens + math.max(0, now - updated_at) * refill_per_second)
      local wait_seconds = 0
      if tokens >= 1 then
        tokens = tokens - 1
      else
        wait_seconds = (1 - tokens) / refill_per_second
      end

      redis.call('HSET', KEYS[1], 'tokens', tokens, 'updated_at', now)
      redis.call('EXPIRE', KEYS[1], ttl)
      return tostring(wait_seconds)
    LUA

    def self.acquire_delay
      per_minute = Integer(ENV.fetch('SESSION_SYNC_RATE_LIMIT_PER_MINUTE', '30'), 10)
      per_minute = per_minute.clamp(1, 30)
      refill_per_second = per_minute / 60.0
      capacity = 1 # History must not burst into the live agent pool.
      ttl = (capacity / refill_per_second).ceil + 60

      Sidekiq.redis do |redis|
        # Sidekiq 7 uses redis-client. Keyword arrays are invalid command arguments.
        Float(redis.call('EVAL', TOKEN_BUCKET_SCRIPT, 1, REDIS_KEY,
                         Time.now.to_f.to_s, refill_per_second.to_s, capacity, ttl))
      end
    rescue ArgumentError, TypeError, RedisClient::Error => e
      Rails.logger.error "[SessionSync] Limiter unavailable, deferring history: #{e.class}"
      60.0
    end
  end
end
