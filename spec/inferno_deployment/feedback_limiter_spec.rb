require_relative '../../lib/inferno_platform_template/feedback_intake'

RSpec.describe InfernoPlatformTemplate::FeedbackIntake::RedisLimiter do
  # Records each command and answers with a canned reply.
  let(:fake_redis) do
    Class.new do
      attr_reader :calls
      attr_accessor :reply

      def initialize
        @calls = []
        @reply = 0
      end

      def call(*args)
        @calls << args
        reply
      end

      def with
        yield self
      end
    end.new
  end
  let(:limiter) { described_class.new(pool: fake_redis) }
  let(:now) { Time.at(1_800_000_000) }

  describe '.source' do
    it 'keys IPv6 clients on their /64 and IPv4 clients on the address' do
      expect(described_class.source('2001:db8:1:2:aaaa::1')).to eq('2001:db8:1:2::/64')
      expect(described_class.source('2001:db8:1:2:bbbb::9')).to eq('2001:db8:1:2::/64')
      expect(described_class.source('2001:db8:1:3::1')).to eq('2001:db8:1:3::/64')
      expect(described_class.source('203.0.113.7')).to eq('203.0.113.7')
      expect(described_class.source('::ffff:203.0.113.7')).to eq('203.0.113.7')
      expect(described_class.source('not an address')).to eq('not an address')
    end
  end

  it 'passes the switch, source, hourly and daily keys and limits to one script' do
    limiter.admit('2001:db8:1:2:aaaa::1', now: now)
    limiter.admit('2001:db8:1:2:bbbb::9', now: now)
    first, second = fake_redis.calls
    expect(first.first(3)).to eq(['EVAL', described_class::SUBMIT_SCRIPT, 4])
    expect(first[3]).to eq('feedback:disabled')
    expect(first[4]).to match(/\Afeedback:ip:\h{24}:500000\z/)
    expect(first[5..]).to eq(['feedback:all:500000', 'feedback:day:20833', 20, 100, 300])
    expect(second).to eq(first)
  end

  it 'maps script results to decisions' do
    { 0 => :ok, 1 => :source_limited, 2 => :global_limited, 3 => :disabled }.each do |reply, decision|
      fake_redis.reply = reply
      expect(limiter.admit('203.0.113.7', now: now)).to eq(decision)
    end
  end

  it 'maps the preview script result and reads the moderation switch' do
    fake_redis.reply = 1
    expect(limiter.preview_allowed?('203.0.113.7', now: now)).to be(true)
    expect(fake_redis.calls.last[3..4]).to eq(["feedback:preview:#{Digest::SHA256.hexdigest('203.0.113.7')[0, 24]}:#{now.to_i / 3600}",
                                               "feedback:preview-all:#{now.to_i / 3600}"])
    fake_redis.reply = 0
    expect(limiter.preview_allowed?('203.0.113.7', now: now)).to be(false)
    fake_redis.reply = 1
    expect(limiter.disabled?).to be(true)
    expect(fake_redis.calls.last).to eq(['EXISTS', 'feedback:disabled'])
  end

  # The script itself runs only against a real Redis. Point FEEDBACK_TEST_REDIS_URL
  # at a disposable database to run these; they delete every feedback:* key there.
  context 'against a real Redis', if: ENV['FEEDBACK_TEST_REDIS_URL'] do
    let(:redis) { RedisClient.new(url: ENV.fetch('FEEDBACK_TEST_REDIS_URL')) }
    let(:limiter) { described_class.new(url: ENV.fetch('FEEDBACK_TEST_REDIS_URL')) }
    let(:hour) { now.to_i / 3600 }
    let(:day) { now.to_i / 86_400 }

    def clear
      keys = redis.call('KEYS', 'feedback:*')
      redis.call('DEL', *keys) unless keys.empty?
    end

    before { clear }
    after { clear }

    def total(key)
      redis.call('GET', key).to_i
    end

    it 'does not count a source that is over its limit against the global totals' do
      results = Array.new(25) { limiter.admit('203.0.113.7', now: now) }
      expect(results.count(:ok)).to eq(20)
      expect(results.last(5)).to all(eq(:source_limited))
      expect(total("feedback:all:#{hour}")).to eq(20)
      expect(total("feedback:day:#{day}")).to eq(20)
    end

    it 'shares one limit across an IPv6 /64' do
      results = Array.new(21) { |i| limiter.admit("2001:db8:1:2::#{i + 1}", now: now) }
      expect(results.last).to eq(:source_limited)
    end

    it 'stops at the hourly and daily totals without counting rejections' do
      redis.call('SET', "feedback:all:#{hour}", 100)
      expect(limiter.admit('203.0.113.8', now: now)).to eq(:global_limited)
      expect(total("feedback:all:#{hour}")).to eq(100)
      redis.call('SET', "feedback:all:#{hour}", 0)
      redis.call('SET', "feedback:day:#{day}", 300)
      expect(limiter.admit('203.0.113.9', now: now)).to eq(:global_limited)
      expect(total("feedback:day:#{day}")).to eq(300)
    end

    it 'caps previews per source and across all sources' do
      results = Array.new(described_class::PREVIEWS_PER_HOUR + 1) { limiter.preview_allowed?('203.0.113.11', now: now) }
      expect(results.count(true)).to eq(described_class::PREVIEWS_PER_HOUR)
      expect(total("feedback:preview-all:#{hour}")).to eq(described_class::PREVIEWS_PER_HOUR)
      redis.call('SET', "feedback:preview-all:#{hour}", described_class::ALL_PREVIEWS_PER_HOUR)
      expect(limiter.preview_allowed?('203.0.113.12', now: now)).to be(false)
    end

    it 'refuses every report while the moderation switch is set' do
      redis.call('SET', 'feedback:disabled', 1)
      expect(limiter.admit('203.0.113.10', now: now)).to eq(:disabled)
      expect(limiter.disabled?).to be(true)
      expect(total("feedback:all:#{hour}")).to eq(0)
    end
  end
end
