require_relative '../../lib/inferno_platform_template/feedback_reference'

RSpec.describe InfernoPlatformTemplate::FeedbackReference do
  it 'derives a fixed fb2- reference with PBKDF2 over the session ID' do
    # Cross-checked with Python: hashlib.pbkdf2_hmac('sha256', b'session-uuid',
    # b'au-inferno-feedback:v2', 600000, 12).hex()
    expect(described_class.for('session-uuid')).to eq('fb2-6263891298eee7b0a0c5c28a')
    expect(described_class.for('9VcZqjUPuIr')).to match(/\Afb2-\h{24}\z/)
  end

  it 'has no reference without a session ID' do
    expect(described_class.for(nil)).to be_nil
    expect(described_class.for('')).to be_nil
  end

  it 'derives once per session ID and keeps the cache bounded' do
    described_class.clear_cache!
    expect(OpenSSL::KDF).to receive(:pbkdf2_hmac).exactly(described_class::CACHE_SIZE + 2).times
      .and_return("\x00".b * described_class::LENGTH)
    3.times { described_class.for('repeat') }
    (described_class::CACHE_SIZE + 1).times { |i| described_class.for("id-#{i}") }
    expect(described_class.instance_variable_get(:@cache).size).to eq(described_class::CACHE_SIZE)
    described_class.clear_cache!
  end
end
