# Reads a session in-process for an event submission and turns it into EventScoring facts.
# Called only after SessionOwnership.owner? said yes.
#
# What it reads, and why each read is allowed (hl7au/au-fhir-inferno#248):
#   results     id, test_id, result, updated_at for the current result of each test, as
#               SummaryBuilder does. result_message only for failed or errored required
#               tests, only to classify the failure, never stored or returned.
#   messages    type only, for the kit's must-support tests (a warning means an element
#               was missing). message text only for failed or errored required tests, to
#               classify the failure. Neither is stored or returned.
#   requests    response_body and url only, only of the request the path's acquisition
#               test recorded. The url is reduced in memory to its origin for
#               EventDocument's leak check and never stored. Never the headers, request
#               body or any other request.
#   input_json  of the pasted path's acquisition result only (the test that loaded the
#               Bundle the run then validated), and from it the bundle_resource input
#               only. Never session_data: core saves inputs there before a run starts, so
#               it can hold a Bundle no run validated.
# The document is parsed in memory to count sections; only counts and IG section codes are
# stored, unless the team also opted in to share it (EventDocument).
require 'json'
require 'set'

module InfernoPlatformTemplate
  module ResultsBoard
    class EventEvidence
      # Message shapes that mean the validator or terminology server failed, not the team's
      # document. Matched against result_message and message text of failed or errored
      # required tests in a path. Where each comes from:
      #
      # inferno_core 1.6.0, lib/inferno/dsl/fhir_resource_validation.rb: the validator call
      # (get_raw_validator_content, conformant?) raises ErrorInValidatorException, which
      # makes the test result `error` with one of these as its message.
      #   "Error occurred in the validator. Review Messages tab or validator service logs..."
      #   validator_error_message: "Connection failed to validator at <url>.", "Timeout while
      #   connecting to validator at", "SSL error connecting to validator at", "Client error
      #   (4xx) connecting to validator at", "Server error (5xx) from validator at",
      #   "Unable to connect to validator at"
      #
      # The HL7 FHIR validator inside validator-wrapper, which reports terminology failures
      # as validation messages (org.hl7.fhir.utilities Messages.properties, read from
      # validator_cli 7.0.3; keys in brackets), plus its HTTP client classes:
      #   [Unable_to_connect_to_terminology_server] "Unable to connect to terminology server at"
      #   [Terminology_TX_Binding_NoServer, Terminology_TX_NoValid_15] "could not be validated
      #     in the absence of a terminology server"
      #   [VALUESET_INC_NO_SERVER] "have not been validated because there is no terminology server"
      #   [Error_expanding_ValueSet_running_without_terminology_services]
      #   [Unable_to_validate_code_without_using_server] "Unable to validate code without
      #     using server because:"
      #   [TX_SERVER_NO_BATCH_RESPONSE, TX_SERVER_BATCH_RESPONSE_SIZE, _MISMATCH] batch
      #     validation answers that cannot be matched to the codes sent
      #   [Terminology_TX_Error_Coding1/2, Terminology_TX_Error_CodeableConcept] "Error <server
      #     error> validating Coding" (the server answered $validate-code with an error)
      #   FhirRequestBuilder: "Error reading Http Response from", "Got error response with no
      #     Content-Type from"; FHIRToolingClient: "Error fetching the server's terminology
      #     capabilities"
      #   Java network exceptions quoted in any of the above (SocketTimeoutException,
      #     ConnectException, UnknownHostException, "Read timed out", "connect timed out")
      INFRASTRUCTURE = [
        /\AError occurred in the validator\./,
        /\b(?:Connection failed to|Timeout while connecting to|SSL error connecting to|Unable to connect to) validator at\b/,
        /\b(?:Client error \(4xx\) connecting to|Server error \(5xx\) from) validator at\b/,
        /Unable to connect to terminology server at\b/,
        /could not be validated in the absence of a terminology server/,
        /have not been validated because there is no terminology server/,
        /Error expanding ValueSet: running without terminology services/,
        /Unable to validate code without using server because:/,
        /The server return null from a batch validation request/,
        /The terminology server \S+ returned .* so the results cannot be matched to the codes/,
        /\AError .{1,500} validating (?:Coding|CodeableConcept)\b/m,
        /Error reading Http Response from\b/,
        /Got error response with no Content-Type from\b/,
        /Error fetching the server's terminology capabilities/,
        /java\.net\.(?:SocketTimeoutException|ConnectException|UnknownHostException|NoRouteToHostException)/,
        /\b(?:Read timed out|connect timed out)\b/
      ].freeze

      Evidence = Struct.new(:summary, :suite, :facts, keyword_init: true)

      # The pasted path's input, as the kit names it (CommonInputsModule).
      PASTED_INPUT = 'bundle_resource'.freeze

      def self.infrastructure?(text)
        text.is_a?(String) && INFRASTRUCTURE.any? { |pattern| pattern.match?(text) }
      end

      def initialize(builder: SummaryBuilder.new)
        @builder = builder
      end

      # Raises SummaryBuilder::NotPublishable with a message fit to show the team.
      def from_session(session_id, event)
        summary = @builder.from_session(session_id)
        unless event.suites.include?(summary.dig('suite', 'id'))
          raise SummaryBuilder::NotPublishable, 'This event scores sessions from its own test suites only: ' \
                                                "#{event.suites.join(', ')}."
        end

        suite = Inferno::Repositories::TestSuites.new.find(summary.dig('suite', 'id'))
        rows = current_results(session_id)
        facts = EventScoring::PATHS.map { |path| path_facts(session_id, suite, path, rows) }
        if facts.none?(&:ran)
          raise SummaryBuilder::NotPublishable, 'This session has not run an AU PS bundle group (pasted, retrieved ' \
                                                'or generated with $summary), so there is nothing to score.'
        end

        Evidence.new(summary: summary, suite: suite, facts: facts)
      end

      private

      # database test id => { id:, test_run_id:, result: } for the current result of each test.
      def current_results(session_id)
        Inferno::Repositories::Results::Model
          .where(test_session_id: session_id)
          .exclude(test_id: nil)
          .select(:id, :test_run_id, :test_id, :result, :updated_at)
          .order(:updated_at)
          .naked
          .each_with_object({}) { |row, latest| latest[row[:test_id].to_s] = row }
      end

      def path_facts(session_id, suite, path, rows)
        tests = EventScoring.path_tests(suite, path)
        result_for = ->(test) { rows[test.database_id.to_s] }
        outcomes = tests.each_with_object({}) do |row, all|
          result = result_for.call(row[:test])
          all[row[:test].id.to_s] = SummaryBuilder::OUTCOME_MAP.fetch(result[:result].to_s, 'not_run') if result
        end

        ms_results = tests.select { |row| EventScoring.must_support?(row[:test]) }
                          .filter_map { |row| result_for.call(row[:test])&.then { |result| [result[:id], row[:test].id.to_s] } }.to_h
        broken = tests.select { |row| row[:required] && %w[fail error].include?(outcomes[row[:test].id.to_s]) }
                      .to_h { |row| [result_for.call(row[:test])[:id], row[:test].id.to_s] }

        acquisition = tests.find { |row| EventScoring.last_segment(row[:test]).match?(path[:acquisition]) }
        acquisition_result = acquisition && result_for.call(acquisition[:test])
        validation = tests.find { |row| EventScoring.validation_test?(row[:test]) }
        validation_result = validation && result_for.call(validation[:test])
        document, source, origin = locate_document(path, acquisition_result)

        EventScoring.path_facts(suite, path, outcomes: outcomes, warned: warned(ms_results), infra: infra(broken),
                                             document: document, document_source: source,
                                             same_run: same_run?(acquisition_result, validation_result),
                                             endpoint_origin: origin)
      end

      # The kit carries the Bundle from the acquisition test to the validation test in
      # scratch, which lasts one run, so a validation pass only speaks for the document the
      # same run obtained.
      def same_run?(acquisition_result, validation_result)
        return true if acquisition_result.nil? || validation_result.nil?

        acquisition_result[:test_run_id] == validation_result[:test_run_id]
      end

      # Test ids whose must-support run recorded a warning or error message. Type only.
      def warned(ms_results)
        return Set.new if ms_results.empty?

        Inferno::Repositories::Messages::Model
          .where(result_id: ms_results.keys, type: %w[warning error])
          .select(:result_id).naked.all
          .to_set { |row| ms_results[row[:result_id]] }
      end

      # Test ids whose failure carries an infrastructure message. Text is read here and
      # dropped; only the classification leaves this method.
      def infra(broken)
        return Set.new if broken.empty?

        found = Set.new
        Inferno::Repositories::Results::Model.where(id: broken.keys).select(:id, :result_message).naked.each do |row|
          found << broken[row[:id]] if self.class.infrastructure?(row[:result_message])
        end
        Inferno::Repositories::Messages::Model.where(result_id: broken.keys).select(:result_id, :message).naked.each do |row|
          found << broken[row[:result_id]] if self.class.infrastructure?(row[:message])
        end
        found
      end

      # [parsed Bundle or nil, source, origin]. source is server_read when the Bundle
      # instance group read its Bundle from the server by ID (scored as retrieved), else nil.
      # origin is the tested server's scheme://host[:port], or nil for a pasted Bundle.
      def locate_document(path, acquisition_result)
        return [nil, nil, nil] unless acquisition_result && acquisition_result[:result] == 'pass'

        request = acquisition_request(acquisition_result[:id], path)
        if request
          source = path[:key] == 'pasted' ? 'server_read' : nil
          return [EventDocument.parse_for_scoring(request[:response_body]), source,
                  EventDocument.origin_of(request[:url])]
        end
        return [nil, nil, nil] unless path[:key] == 'pasted'

        [EventDocument.parse_for_scoring(pasted_input(acquisition_result[:id])), nil, nil]
      end

      # The bundle_resource value the pasted path's acquisition test ran with, from that
      # result's own input_json (core records every input a test ran with there). Only this
      # one column of this one row is read, and only this one input is kept from it.
      def pasted_input(result_id)
        inputs = JSON.parse(Inferno::Repositories::Results::Model.where(id: result_id).get(:input_json).to_s)
        input = inputs.find { |item| item.is_a?(Hash) && item['name'] == PASTED_INPUT } if inputs.is_a?(Array)
        input && input['value'].is_a?(String) ? input['value'] : nil
      rescue JSON::ParserError
        nil
      end

      # { url:, response_body: } of the request the acquisition test recorded for this
      # result: requests.result_id is the result the request was made in. For $summary the
      # kit names its request summary_operation; the retrieve and read-by-ID tests make one.
      def acquisition_request(result_id, path)
        requests = Inferno::Repositories::Requests::Model
          .where(result_id: result_id).exclude(response_body: nil)
          .select(:index, :name, :url, :response_body).order(:index).naked.all
        requests = requests.select { |row| row[:name].to_s == 'summary_operation' } if path[:key] == 'generated'
        requests.last&.slice(:url, :response_body)
      end
    end
  end
end
