# Facts about a suite that the board shows next to an entry: which kit and IG version it
# belongs to, and how its tests group for the per-group counts. Everything here comes from
# suite metadata, gem versions and process configuration, never from a session.
require 'uri'

module InfernoPlatformTemplate
  module ResultsBoard
    module SuiteCatalog
      # Suites the board accepts, by id prefix. CI-build suites (<prefix>_ci_build) track
      # an unpublished IG build that changes under them, so they have no board.
      KITS = [
        { prefix: 'au_core_', kit_name: 'AU Core Test Kit', gem: 'au_core_test_kit',
          ig_short_name: 'AU Core', ig_package: 'hl7.fhir.au.core' },
        { prefix: 'au_ps_', kit_name: 'AU PS Test Kit', gem: 'au_ps_inferno',
          ig_short_name: 'AU PS', ig_package: 'hl7.fhir.au.ps' }
      ].freeze

      # "AU Core v2.0.0", "AU Core v3.0.0-preview1", "AU PS 1.1.0-draft Test Suite".
      IG_VERSION = /\bv?(\d+\.\d+\.\d+(?:-[A-Za-z0-9.]+)?)/

      module_function

      def kit_for(suite_id)
        id = suite_id.to_s
        return nil if id.end_with?('_ci_build')

        KITS.find { |kit| id.start_with?(kit[:prefix]) }
      end

      def publishable?(suite)
        !suite.nil? && !kit_for(suite.id).nil? && !ig_version(suite).nil?
      end

      def ig_version(suite)
        suite.title.to_s[IG_VERSION, 1]
      end

      # The facts recorded with an entry. String keys: this is part of the summary document
      # whose canonical JSON is digested.
      def info(suite)
        kit = kit_for(suite.id)
        return nil if kit.nil?

        {
          'suite' => { 'id' => suite.id.to_s, 'title' => clean(suite.title), 'version' => suite.version&.to_s },
          'ig' => { 'shortName' => kit[:ig_short_name], 'package' => kit[:ig_package], 'version' => ig_version(suite) },
          'kit' => { 'name' => kit[:kit_name], 'version' => kit_version(kit, suite) },
          'infernoCoreVersion' => (defined?(Inferno::VERSION) ? Inferno::VERSION.to_s : nil),
          'validator' => validator_label,
          'terminologyServer' => terminology_host
        }
      end

      def kit_version(kit, suite)
        Gem.loaded_specs[kit[:gem]]&.version&.to_s || suite.version&.to_s
      end

      # An operator-set label (RESULTS_BOARD_VALIDATOR_LABEL, for example
      # "validator-wrapper 1.0.68"). The validator URL itself is an in-cluster address and
      # is never published; dev tracks :latest, so no version is knowable from config.
      def validator_label
        label = ENV['RESULTS_BOARD_VALIDATOR_LABEL'].to_s.gsub(/[^A-Za-z0-9 ._:+()-]/, '').strip
        label.empty? ? nil : label[0, 120]
      end

      # The hostname of the configured terminology server, only when it is a public https
      # endpoint. Never a path or a per-session URL.
      def terminology_host
        uri = URI.parse(ENV['TX_SERVER_URL'].to_s)
        uri.is_a?(URI::HTTPS) && uri.host.to_s.match?(/\A[a-z0-9.-]+\z/i) ? uri.host : nil
      rescue URI::InvalidURIError
        nil
      end

      # The groups the per-group counts are reported for. AU Core wraps every test in one
      # top-level "FHIR API" group, so one level of counts would say nothing; a suite with a
      # single top-level group reports that group's children instead.
      def reporting_groups(suite, options = nil)
        groups = suite.groups(options)
        if groups.size == 1
          children = groups.first.groups(options)
          return children unless children.empty?
        end
        groups
      end

      def tests_in(runnable, options = nil)
        own = runnable.respond_to?(:tests) ? runnable.tests(options) : []
        own + runnable.groups(options).flat_map { |group| tests_in(group, options) }
      end

      def clean(text, max = 200)
        text.to_s.gsub(/[\x00-\x1f\x7f\p{Cf}]/, ' ').squeeze(' ').strip[0, max]
      end
    end
  end
end
