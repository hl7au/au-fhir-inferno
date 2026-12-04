require_relative 'support/results_board_event_support'
require 'tmpdir'

RSpec.describe InfernoPlatformTemplate::ResultsBoard::EventConfig, :results_board do
  let(:valid) do
    {
      'id' => 'x-event', 'name' => 'X', 'starts_at' => '2027-01-01T09:00:00+10:00', 'ends_at' => '2027-01-02T09:00:00+10:00',
      'suites' => ['au_ps_v100'], 'registration' => { 'code_required' => false }
    }
  end

  def invalid(data)
    expect { described_class.parse(data, 'x-event.yml') }.to raise_error(described_class::Invalid)
  end

  it 'loads the shipped demo event with default points and every state ahead of it' do
    event = described_class.load!.fetch('au-ps-demo-2026')
    expect(event.name).to eq('AU PS practice track (demo)')
    expect(event.points).to eq(described_class::SCORING_DEFAULTS)
    expect(event.code_required).to be(true)
    expect(event.code_env).to eq('RESULTS_BOARD_EVENT_CODE_AU_PS_DEMO_2026')
    expect(event.practice_ends).to be <= event.starts_at
  end

  it 'reads the screenshot storage cap, 200 MB unless the file sets a whole number of MB' do
    expect(described_class.parse(valid, 'x-event.yml').screenshot_storage_bytes).to eq(200 * 1024 * 1024)
    expect(described_class.parse(valid.merge('screenshot_storage_mb' => 50), 'x-event.yml').screenshot_storage_mb).to eq(50)
    invalid(valid.merge('screenshot_storage_mb' => 0))
    invalid(valid.merge('screenshot_storage_mb' => '200'))
  end

  it 'fails loudly naming an unknown or missing key, top level or nested' do
    expect { described_class.parse(valid.merge('starts' => 'x'), 'x-event.yml') }
      .to raise_error(described_class::Invalid, 'x-event.yml: unknown key starts')
    expect { described_class.parse(valid.merge('scoring' => { 'generatd' => 60 }), 'x-event.yml') }
      .to raise_error(described_class::Invalid, 'x-event.yml: unknown key scoring.generatd')
    expect { described_class.parse(valid.merge('registration' => { 'code' => 'abc' }), 'x-event.yml') }
      .to raise_error(described_class::Invalid, 'x-event.yml: unknown key registration.code')
    expect { described_class.parse(valid.except('suites'), 'x-event.yml') }
      .to raise_error(described_class::Invalid, 'x-event.yml: missing key suites')
  end

  it 'refuses bad values' do
    invalid(valid.merge('starts_at' => '2027-01-01T09:00:00'))
    invalid(valid.merge('ends_at' => '2026-12-01T09:00:00+10:00'))
    invalid(valid.merge('practice_ends' => '2027-01-01T10:00:00+10:00'))
    invalid(valid.merge('suites' => ['au_core_v200']))
    invalid(valid.merge('suites' => ['au_ps_ci_build']))
    invalid(valid.merge('scoring' => { 'generated' => -1 }))
    invalid(valid.merge('scoring' => { 'generated' => '60' }))
    invalid(valid.merge('registration' => { 'code_required' => true }))
    invalid(valid.merge('link' => 'http://insecure.example'))
    invalid(valid.merge('archived' => 'yes'))
    invalid(valid.merge('id' => 'Bad_Id'))
  end

  it 'refuses a file whose id is not its name, and a typo in a file on disk' do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'other.yml'), valid.to_yaml)
      expect { described_class.load!(dir) }.to raise_error(described_class::Invalid, /must match the file name/)
      File.delete(File.join(dir, 'other.yml'))
      File.write(File.join(dir, 'x-event.yml'), valid.merge('intrerop' => true).to_yaml)
      expect { described_class.load!(dir) }.to raise_error(described_class::Invalid, 'x-event.yml: unknown key intrerop')
    end
  end

  it 'overrides single points and keeps the rest' do
    event = described_class.parse(valid.merge('scoring' => { 'pasted' => 0 }), 'x-event.yml')
    expect(event.points).to include('pasted' => 0, 'generated' => 60)
  end

  it 'moves through upcoming, practice, live, ended and archived' do
    start = Time.iso8601('2027-01-01T09:00:00+10:00')
    event = described_class.parse(valid.merge('practice_ends' => '2027-01-01T09:00:00+10:00'), 'x-event.yml')
    expect(event.state(start - 1)).to eq('practice')
    expect(event.state(start)).to eq('live')
    expect(event.state(start + 86_400)).to eq('ended')
    expect(described_class.parse(valid, 'x-event.yml').state(start - 1)).to eq('upcoming')
    expect(described_class.parse(valid.merge('archived' => true), 'x-event.yml').state(start + 10)).to eq('archived')
    expect(event.open_for_attempts?(start - 1)).to be(true)
    expect(event.open_for_attempts?(start + 86_400)).to be(false)
  end

  it 'places the daily reset boundary at the time of day practice ends' do
    ends = Time.iso8601('2027-01-01T09:00:00+10:00')
    event = described_class.parse(valid.merge('practice_ends' => ends.iso8601), 'x-event.yml')
    expect(event.reset_boundary(ends - (3 * 86_400) + 60)).to eq(ends - (3 * 86_400))
    expect(event.reset_boundary(ends - 60)).to eq(ends - 86_400)
    expect(event.reset_boundary(ends)).to be_nil
  end

  it 'reads the registration code from the named variable, never the file' do
    event = described_class.parse(valid.merge('registration' => { 'code_required' => true, 'code_env' => 'BOARD_TEST_CODE' }),
                                  'x-event.yml')
    previous = ENV.fetch('BOARD_TEST_CODE', nil)
    ENV.delete('BOARD_TEST_CODE')
    expect(event.registration_code).to be_nil
    ENV['BOARD_TEST_CODE'] = 'open-sesame'
    expect(event.registration_code).to eq('open-sesame')
  ensure
    previous.nil? ? ENV.delete('BOARD_TEST_CODE') : ENV['BOARD_TEST_CODE'] = previous
  end
end
