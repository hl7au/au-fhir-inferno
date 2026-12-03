# Sets the hosted instance's default FHIR server for suites whose kit default is wrong here.
#
# WHY THIS EXISTS
#
# An AU Core suite takes its `url` default from the kit's generator config, which holds one
# server for every IG version (default_fhir_server in au-fhir-core-inferno's
# config.basic.json), so every version defaults to fhir.hl7.org.au. That server carries the
# published releases. A snapshot (a preview or draft build of an IG) is served by the
# Sparked Smile server instead, so on this instance its suites default there: published
# versions to fhir.hl7.org.au, snapshots to Smile.
#
# This is configuration of the hosted instance, not kit behaviour: someone running the kit
# locally keeps the kit's own default, which is why it lives here rather than in the kit.
#
# HOW
#
# inferno_core's `config(inputs:)` DSL applies to the runnable and every group and test
# under it (Inferno::DSL::Configurable#config), and a field set through configuration takes
# precedence over the one the input was declared with (Inferno::Entities::Input#merge).
# config.ru and worker.rb call apply! right after Inferno::Application.finalize!, once the
# kits' suites are registered, as they do for FeedbackLinks.apply!.
#
# A suite listed here that is not registered (retired, or renamed by a kit upgrade) is
# logged and skipped, and any error is logged and swallowed: a stale entry must never stop
# the app from booting, and the cost of failing is only the kit's own default.
module InfernoPlatformTemplate
  module SuiteInputDefaults
    PUBLISHED_SERVER = 'https://fhir.hl7.org.au/aucore/fhir/DEFAULT'.freeze
    SNAPSHOT_SERVER = 'https://smile.sparked-fhir.com/aucore/fhir/DEFAULT'.freeze

    # Suite id => default for its `url` input. The AU Core kit already defaults its published
    # versions (au_core_v100, au_core_v200) to PUBLISHED_SERVER, so they need no entry. The
    # AU PS kit declares no `url` default at all, so both its suites are listed. When a suite
    # is retired, remove its line (the boot log names any stale entry).
    #
    # Known gap: fhir.hl7.org.au answers 400 to Patient/$summary, so an AU PS 1.0.0 session
    # left on its default fails the $summary test until that server supports the operation.
    # The default follows the published/snapshot rule regardless.
    URL_DEFAULTS = {
      'au_core_v300_preview1' => SNAPSHOT_SERVER,
      'au_ps_v100' => PUBLISHED_SERVER,
      'au_ps_v110_draft' => SNAPSHOT_SERVER
    }.freeze

    def self.apply(suites, url_defaults = URL_DEFAULTS, logger: nil)
      by_id = suites.to_h { |suite| [suite.id.to_s, suite] }

      url_defaults.each do |suite_id, url|
        suite = by_id[suite_id]
        if suite.nil?
          logger&.warn("SuiteInputDefaults: suite #{suite_id} is not registered; its url default is not set")
          next
        end

        suite.config(inputs: { url: { default: url } })
      end
    end

    def self.apply!
      apply(Inferno::Repositories::TestSuites.new.all, logger: Inferno::Application[:logger])
    rescue StandardError => e
      Inferno::Application[:logger]&.warn("SuiteInputDefaults skipped: #{e.class}: #{e.message}")
    end
  end
end
