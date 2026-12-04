# Redis-backed limits for the board's write endpoints, and its kill switch. Written in the
# same pattern as FeedbackIntake::RedisLimiter (one Lua script per decision, so the checks
# and increments are atomic across web pods) but in its own key space, so the two features
# are paused and limited independently.
#
#   redis-cli SET board:disabled 1    pause publishing (previews and publishes answer 503)
#   redis-cli DEL board:disabled      resume
#
# A publish counts against its source (an IPv4 address or an IPv6 /64) and then against
# hourly and daily totals, which move only for an admitted publish, so a source already
# over its own limit cannot exhaust them. Previews and withdrawals have their own buckets.
# Withdrawals ignore the kill switch: a withdrawn entry's reads answer with its id, status
# and date only, so taking an entry down only ever reduces what is public.
# Callers fail closed on RedisClient::Error.
require 'digest'
require 'redis-client'
require_relative '../feedback_intake'

module InfernoPlatformTemplate
  module ResultsBoard
    class Limiter
      DISABLED_KEY = 'board:disabled'.freeze
      SOURCE_PER_HOUR = 10
      ALL_PER_HOUR = 100
      ALL_PER_DAY = 300
      PREVIEWS_PER_HOUR = 60
      ALL_PREVIEWS_PER_HOUR = 1000
      WITHDRAWALS_PER_HOUR = 20
      # Event writes: [per source per hour, everyone per hour]. A connectathon room shares
      # one address, so the per-source limits are sized for a room, not a person.
      EVENT_LIMITS = {
        register: [30, 300], submit: [120, 2000], report: [120, 1000], team: [60, 600]
      }.freeze
      RESULTS = { 0 => :ok, 1 => :source_limited, 2 => :global_limited, 3 => :disabled }.freeze

      PUBLISH_SCRIPT = <<~LUA.freeze
        if redis.call('EXISTS', KEYS[1]) == 1 then return 3 end
        local source = redis.call('INCR', KEYS[2])
        if source == 1 then redis.call('EXPIRE', KEYS[2], 7200) end
        if source > tonumber(ARGV[1]) then return 1 end
        local hour = tonumber(redis.call('GET', KEYS[3]) or '0')
        local day = tonumber(redis.call('GET', KEYS[4]) or '0')
        if hour >= tonumber(ARGV[2]) or day >= tonumber(ARGV[3]) then return 2 end
        if redis.call('INCR', KEYS[3]) == 1 then redis.call('EXPIRE', KEYS[3], 7200) end
        if redis.call('INCR', KEYS[4]) == 1 then redis.call('EXPIRE', KEYS[4], 172800) end
        return 0
      LUA

      PREVIEW_SCRIPT = <<~LUA.freeze
        if redis.call('EXISTS', KEYS[1]) == 1 then return 3 end
        local source = redis.call('INCR', KEYS[2])
        if source == 1 then redis.call('EXPIRE', KEYS[2], 7200) end
        if source > tonumber(ARGV[1]) then return 1 end
        local all = redis.call('INCR', KEYS[3])
        if all == 1 then redis.call('EXPIRE', KEYS[3], 7200) end
        if all > tonumber(ARGV[2]) then return 2 end
        return 0
      LUA

      WITHDRAW_SCRIPT = <<~LUA.freeze
        local source = redis.call('INCR', KEYS[1])
        if source == 1 then redis.call('EXPIRE', KEYS[1], 7200) end
        if source > tonumber(ARGV[1]) then return 1 end
        return 0
      LUA

      def initialize(url: ENV.fetch('REDIS_URL', 'redis://localhost:6379'), pool: nil)
        @pool = pool || RedisClient.config(url: url).new_pool(size: 5, timeout: 0.5)
      end

      # One of :ok, :source_limited, :global_limited or :disabled.
      def admit_publish(ip, now: Time.now)
        hour = now.to_i / 3600
        day = now.to_i / 86_400
        keys = [DISABLED_KEY, "board:ip:#{digest(ip)}:#{hour}", "board:all:#{hour}", "board:day:#{day}"]
        eval_script(PUBLISH_SCRIPT, keys, SOURCE_PER_HOUR, ALL_PER_HOUR, ALL_PER_DAY)
      end

      def admit_preview(ip, now: Time.now)
        hour = now.to_i / 3600
        keys = [DISABLED_KEY, "board:preview:#{digest(ip)}:#{hour}", "board:preview-all:#{hour}"]
        eval_script(PREVIEW_SCRIPT, keys, PREVIEWS_PER_HOUR, ALL_PREVIEWS_PER_HOUR)
      end

      def admit_withdraw(ip, now: Time.now)
        keys = ["board:withdraw:#{digest(ip)}:#{now.to_i / 3600}"]
        eval_script(WITHDRAW_SCRIPT, keys, WITHDRAWALS_PER_HOUR)
      end

      # Event registrations, submissions, reports and listing changes. Same script and kill
      # switch as previews: one bucket per kind, per source and overall.
      def admit_event(kind, ip, now: Time.now)
        source_limit, all_limit = EVENT_LIMITS.fetch(kind)
        hour = now.to_i / 3600
        keys = [DISABLED_KEY, "board:event:#{kind}:#{digest(ip)}:#{hour}", "board:event:#{kind}-all:#{hour}"]
        eval_script(PREVIEW_SCRIPT, keys, source_limit, all_limit)
      end

      def disabled?
        @pool.with { |redis| redis.call('EXISTS', DISABLED_KEY) } == 1
      end

      private

      def eval_script(script, keys, *limits)
        RESULTS.fetch(@pool.with { |redis| redis.call('EVAL', script, keys.size, *keys, *limits) })
      end

      def digest(ip)
        Digest::SHA256.hexdigest(FeedbackIntake::RedisLimiter.source(ip))[0, 24]
      end
    end
  end
end
