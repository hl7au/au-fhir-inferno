# The results board: a vendor who ran a test session here can publish a redacted summary
# of it, get a badge, and appear on an unranked board per IG version.
#
# THE SECURITY POSTURE (hl7au/au-fhir-inferno#248)
#
# Inferno's API is unauthenticated: anyone holding a session ID can read that session's
# inputs and recorded requests, bearer tokens included. So the board never links to a
# session, never stores or returns a session ID and never proxies session data. Publishing
# is a server-side, in-process read of the session's current results (outcome columns
# only), reduced to an allowlisted summary and copied into the board's own tables. The
# browser supplies only the session ID, the publisher declaration and consent; it never
# supplies result data. Test titles and IDs come from suite metadata, not from result rows.
#
# Everything is off unless RESULTS_BOARD_ENABLED=true: the middleware passes every request
# through, the pages show a "not enabled here" state and no link reaches the suite UI.
#
# Layout (lib/inferno_platform_template/results_board/):
#   schema.rb             board_ tables, created idempotently (Schema.ensure!)
#   store.rb              the only code that reads or writes board_ tables
#   suite_catalog.rb      kit, IG and reporting-group facts derived from suite metadata
#   summary_builder.rb    session -> allowlisted summary (and the seed's synthetic path)
#   session_ownership.rb  the one seam that decides who may publish a session
#   declaration.rb        publisher names and consent: validation and sanitising
#   limiter.rb            Redis limits and the board:disabled kill switch
#   presenter.rb          store rows -> public JSON (the single allowlist for output)
#   badge.rb              SVG badge renderer
#   fhir_mapper.rb        entry -> FHIR R4 TestReport, search Bundle, CapabilityStatement
#   middleware.rb         the Rack routes under /board/
#   session_link.rb       "Publish this result" footer link on AU suites
#   demo_seed.rb          synthetic demo publishers and entries
require_relative 'results_board/schema'
require_relative 'results_board/store'
require_relative 'results_board/suite_catalog'
require_relative 'results_board/summary_builder'
require_relative 'results_board/session_ownership'
require_relative 'results_board/declaration'
require_relative 'results_board/limiter'
require_relative 'results_board/presenter'
require_relative 'results_board/badge'
require_relative 'results_board/fhir_mapper'
require_relative 'results_board/middleware'
require_relative 'results_board/session_link'

module InfernoPlatformTemplate
  module ResultsBoard
    # Shown on every board page and returned by /board/api/config and every entry.
    NOTICE = 'Results on this board are self-published by each system\'s vendor from a test run on ' \
             'this service. They reflect the test data the vendor loaded into their system, are not ' \
             'certification or endorsement by HL7 Australia, Sparked or CSIRO, and expire.'.freeze

    NOT_RANKED = 'Entries are listed alphabetically by organisation and are not ranked. Test counts depend ' \
                 'on the data each vendor loaded, so they are not comparable between systems.'.freeze

    DEFAULT_EXPIRY_MONTHS = 12

    def self.enabled?
      ENV['RESULTS_BOARD_ENABLED'] == 'true'
    end

    # Months from the run's finish to the entry's expiry (RESULTS_BOARD_EXPIRY_MONTHS).
    def self.expiry_months
      months = ENV.fetch('RESULTS_BOARD_EXPIRY_MONTHS', DEFAULT_EXPIRY_MONTHS).to_i
      months.between?(1, 60) ? months : DEFAULT_EXPIRY_MONTHS
    end
  end
end
