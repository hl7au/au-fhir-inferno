require 'inferno'
require_relative '../../lib/inferno_platform_template/suite_input_defaults'

# Uses real inferno_core DSL classes rather than a stand-in, because the behaviour under test
# is inferno_core's: that configuration applied to a suite after it is defined reaches every
# group and test under it, and overrides the default the input was declared with while
# keeping its other fields.

# Defined outside the example group: constants assigned inside an RSpec block land on the
# example group class, which the Class.new bodies below cannot resolve.
KIT_DEFAULT = 'https://kit-default.example/fhir'.freeze
SNAPSHOT_SERVER = 'https://snapshot.example/fhir'.freeze

RSpec.describe InfernoPlatformTemplate::SuiteInputDefaults do
  # Inferno registers every runnable id globally, so the suites are built and configured once
  # for the file rather than per example.
  before(:context) do
    build = lambda do |suite_id|
      Class.new(Inferno::TestSuite) do
        id suite_id
        input :url, title: 'FHIR Endpoint', description: 'URL of the FHIR endpoint', default: KIT_DEFAULT

        group do
          id :"#{suite_id}_group"
          input :url

          test do
            id :"#{suite_id}_test"
            input :url
            run {}
          end
        end
      end
    end

    @snapshot_suite = build.call(:suite_input_defaults_snapshot)
    @published_suite = build.call(:suite_input_defaults_published)

    described_class.apply(
      [@snapshot_suite, @published_suite],
      { 'suite_input_defaults_snapshot' => SNAPSHOT_SERVER }
    )
  end

  it 'sets the default the session form shows for a listed suite' do
    expect(@snapshot_suite.available_inputs[:url].default).to eq(SNAPSHOT_SERVER)
  end

  it 'keeps the other fields of the input' do
    input = @snapshot_suite.available_inputs[:url]

    expect(input.title).to eq('FHIR Endpoint')
    expect(input.description).to eq('URL of the FHIR endpoint')
  end

  it 'reaches the groups and tests under the suite' do
    group = @snapshot_suite.groups.first
    test = group.tests.first

    expect(group.available_inputs[:url].default).to eq(SNAPSHOT_SERVER)
    expect(test.config.input(:url).default).to eq(SNAPSHOT_SERVER)
  end

  it 'leaves a suite that is not listed on the kit default' do
    expect(@published_suite.available_inputs[:url].default).to eq(KIT_DEFAULT)
  end

  it 'logs and skips a listed suite that is not registered' do
    logger = instance_double(Logger, warn: nil)

    described_class.apply([@published_suite], { 'retired_suite' => SNAPSHOT_SERVER }, logger:)

    expect(logger).to have_received(:warn).with(/retired_suite is not registered/)
    expect(@published_suite.available_inputs[:url].default).to eq(KIT_DEFAULT)
  end

  it 'lists only AU Core or AU PS suites' do
    expect(described_class::URL_DEFAULTS.keys).to all(match(/\Aau_(core|ps)_/))
  end
end
