# An entry as a FHIR R4 TestReport, for tools that would rather read FHIR than the board's
# own JSON. Built from the same public fields as the JSON entry (Presenter), so it carries
# nothing the JSON does not.
#
# Mapping, chosen to be honest rather than flattering:
#   TestReport.result  fail    when any required test failed or errored
#                      pass    only for a full-suite run whose required tests all passed
#                              or were omitted
#                      pending otherwise (a partial run, or required tests skipped): the
#                              outcome is undecided, not passed
#   TestReport.status  completed for live, expired and superseded entries. A withdrawn
#                      entry is not a TestReport any more: its read answers 410 Gone with
#                      an OperationOutcome giving only its id and the date, and searches
#                      never return it
#   test.action.assert.result  pass, fail, error; skip for skip, omit and not run (the
#                      exact Inferno outcome is in the inferno-outcome extension)
# There is no TestReport.score: the board does not score.
require 'time'

module InfernoPlatformTemplate
  module ResultsBoard
    module FhirMapper
      # The one base for every extension and identifier system the board defines.
      BASE_URL = 'https://inferno.hl7.org.au/board/fhir'.freeze
      EXT = "#{BASE_URL}/StructureDefinition".freeze
      FHIR_JSON = 'application/fhir+json'.freeze

      module_function

      def test_report(row, base_url, now = Time.now)
        entry = Presenter.entry(row, base_url, now)
        {
          resourceType: 'TestReport',
          id: entry[:id],
          extension: extensions(entry),
          identifier: { system: "#{BASE_URL}/entry", value: entry[:id] },
          name: entry[:tested],
          status: 'completed',
          testScript: {
            identifier: { system: "#{BASE_URL}/suite", value: "#{entry.dig(:suite, 'id')}|#{entry.dig(:suite, 'version')}" },
            display: "#{entry.dig(:suite, 'title')} (#{entry.dig(:kit, 'name')} #{entry.dig(:kit, 'version')})"
          },
          result: overall_result(entry),
          tester: entry.dig(:publisher, :organisation),
          issued: entry[:publishedAt],
          participant: [
            { type: 'test-engine', uri: "#{BASE_URL}/kit/#{slug(entry.dig(:kit, 'name'))}/#{entry.dig(:kit, 'version')}",
              display: "#{entry.dig(:kit, 'name')} #{entry.dig(:kit, 'version')} on Inferno #{entry[:infernoCoreVersion]}" },
            { type: 'server', uri: "#{BASE_URL}/publisher/#{entry.dig(:publisher, :slug)}",
              display: [entry.dig(:publisher, :product), entry.dig(:publisher, :productVersion)].compact.join(' ') }
          ],
          test: entry[:tests].map { |test| test_component(test) }
        }
      end

      def overall_result(entry)
        required = entry[:totals]['required']
        return 'fail' if required['fail'].positive? || required['error'].positive?
        return 'pass' if entry[:scope] == 'full_suite' && (required['skip'] + required['not_run']).zero?

        'pending'
      end

      def extensions(entry)
        [
          { url: "#{EXT}/board-status", valueCode: entry[:state] },
          { url: "#{EXT}/scope", valueCode: entry[:scope] },
          { url: "#{EXT}/kit-version", valueString: "#{entry.dig(:kit, 'name')} #{entry.dig(:kit, 'version')}" },
          { url: "#{EXT}/ig-version", valueString: "#{entry.dig(:ig, 'package')}##{entry.dig(:ig, 'version')}" },
          { url: "#{EXT}/inferno-core-version", valueString: entry[:infernoCoreVersion] },
          { url: "#{EXT}/validator", valueString: entry[:validator] },
          { url: "#{EXT}/terminology-server", valueString: entry[:terminologyServer] },
          { url: "#{EXT}/run-finished", valueDateTime: entry[:runFinishedAt] },
          { url: "#{EXT}/expires", valueDateTime: entry[:expiresAt] },
          { url: "#{EXT}/verification-level", valueCode: entry.dig(:publisher, :verificationLevel) },
          { url: "#{EXT}/evidence-digest", valueString: "sha256:#{entry[:evidenceDigest]}" }
        ].reject { |extension| extension.values.last.to_s.strip.empty? }
      end

      def test_component(test)
        outcome = test['outcome']
        {
          extension: [
            { url: "#{EXT}/inferno-outcome", valueCode: outcome },
            { url: "#{EXT}/optional", valueBoolean: test['optional'] }
          ],
          name: [test['shortId'], test['title']].reject { |part| part.to_s.empty? }.join(' '),
          description: test['id'],
          action: [{ assert: { result: assert_result(outcome) } }]
        }
      end

      def assert_result(outcome)
        { 'pass' => 'pass', 'fail' => 'fail', 'error' => 'error' }.fetch(outcome, 'skip')
      end

      def search_bundle(rows, base_url, self_url, now = Time.now)
        {
          resourceType: 'Bundle',
          type: 'searchset',
          total: rows.size,
          link: [{ relation: 'self', url: self_url }],
          entry: rows.map do |row|
            { fullUrl: "#{base_url}/board/fhir/TestReport/#{row[:public_id]}",
              resource: test_report(row, base_url, now), search: { mode: 'match' } }
          end
        }
      end

      def capability_statement(base_url, now = Time.now)
        {
          resourceType: 'CapabilityStatement',
          status: 'active',
          date: now.utc.iso8601,
          publisher: 'AU Inferno results board',
          kind: 'instance',
          implementation: { description: 'AU Inferno results board (read only)', url: "#{base_url}/board/fhir" },
          fhirVersion: '4.0.1',
          format: ['json'],
          rest: [{
            mode: 'server',
            documentation: NOTICE,
            resource: [{
              type: 'TestReport',
              interaction: [{ code: 'read' }, { code: 'search-type' }],
              searchParam: [{
                name: 'testscript', type: 'token',
                documentation: 'The Inferno suite ID, for example au_core_v200. Returns live, unexpired entries only.'
              }]
            }]
          }]
        }
      end

      def withdrawn_outcome(row)
        withdrawn = Presenter.withdrawn(row)
        operation_outcome('deleted', "TestReport #{withdrawn[:id]} was withdrawn by its publisher" \
                                     "#{withdrawn[:statusChangedAt] ? " on #{withdrawn[:statusChangedAt]}" : ''}.")
      end

      def operation_outcome(code, text)
        { resourceType: 'OperationOutcome', issue: [{ severity: 'error', code: code, diagnostics: text }] }
      end

      def slug(text)
        text.to_s.downcase.gsub(/[^a-z0-9]+/, '-').gsub(/\A-|-\z/, '')
      end
    end
  end
end
