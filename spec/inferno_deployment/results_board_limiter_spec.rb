require_relative 'support/results_board_support'

RSpec.describe InfernoPlatformTemplate::ResultsBoard::Limiter do
  # Records each command and answers with a canned reply, as in feedback_limiter_spec.rb.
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
  let(:source) { Digest::SHA256.hexdigest('2001:db8:1:2::/64')[0, 24] }

  it 'checks the kill switch, then the source, hourly and daily publish limits in one script' do
    limiter.admit_publish('2001:db8:1:2:aaaa::1', now: now)
    call = fake_redis.calls.last
    expect(call.first(3)).to eq(['EVAL', described_class::PUBLISH_SCRIPT, 4])
    expect(call[3..]).to eq(['board:disabled', "board:ip:#{source}:500000", 'board:all:500000', 'board:day:20833',
                             10, 100, 300])
  end

  it 'keeps previews and withdrawals in their own buckets; withdrawals ignore the kill switch' do
    limiter.admit_preview('203.0.113.7', now: now)
    preview = fake_redis.calls.last
    expect(preview[1]).to eq(described_class::PREVIEW_SCRIPT)
    expect(preview[3..]).to eq(['board:disabled', "board:preview:#{Digest::SHA256.hexdigest('203.0.113.7')[0, 24]}:500000",
                                'board:preview-all:500000', 60, 1000])
    limiter.admit_withdraw('203.0.113.7', now: now)
    withdraw = fake_redis.calls.last
    expect(withdraw[2..]).to eq([1, "board:withdraw:#{Digest::SHA256.hexdigest('203.0.113.7')[0, 24]}:500000", 20])
    expect(described_class::WITHDRAW_SCRIPT).not_to include('EXISTS')
  end

  it 'maps script results to decisions and reads the kill switch' do
    { 0 => :ok, 1 => :source_limited, 2 => :global_limited, 3 => :disabled }.each do |reply, decision|
      fake_redis.reply = reply
      expect(limiter.admit_publish('203.0.113.7', now: now)).to eq(decision)
      expect(limiter.admit_preview('203.0.113.7', now: now)).to eq(decision)
    end
    fake_redis.reply = 1
    expect(limiter.disabled?).to be(true)
    expect(fake_redis.calls.last).to eq(%w[EXISTS board:disabled])
  end

  # Runs the real Lua against Redis when one is available, as the feedback limiter's spec
  # does (quality-control.yaml sets FEEDBACK_TEST_REDIS_URL).
  describe 'against Redis', if: ENV['FEEDBACK_TEST_REDIS_URL'] do
    let(:redis) { RedisClient.config(url: ENV.fetch('FEEDBACK_TEST_REDIS_URL')).new_client }
    let(:limiter) { described_class.new(url: ENV.fetch('FEEDBACK_TEST_REDIS_URL')) }

    before { redis.call('FLUSHDB') }
    after { redis.call('FLUSHDB') }

    it 'limits a source, honours the kill switch and lets withdrawals through it' do
      results = Array.new(11) { limiter.admit_publish('198.51.100.1', now: now) }
      expect(results.first(10)).to all(eq(:ok))
      expect(results.last).to eq(:source_limited)
      redis.call('SET', 'board:disabled', '1')
      expect(limiter.admit_publish('198.51.100.2', now: now)).to eq(:disabled)
      expect(limiter.admit_preview('198.51.100.2', now: now)).to eq(:disabled)
      expect(limiter.admit_withdraw('198.51.100.2', now: now)).to eq(:ok)
      expect(limiter.disabled?).to be(true)
    end
  end
end
