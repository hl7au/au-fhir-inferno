# Turns a test session into the allowlisted summary the board stores.
#
# REDACTION BY CONSTRUCTION
#
# The read selects only test_id, result and updated_at from Inferno's results table. It
# never loads result_message, input_json, output_json, messages, requests or headers, and
# it does not use Repositories::Results#current_results_for_test_session, which eager
# loads messages and request summaries. Test IDs, short IDs and titles are then taken from
# the suite's metadata, keyed by the result's test ID, so nothing a session wrote reaches
# the summary except an outcome from a fixed vocabulary. A result row whose test is not in
# the suite is dropped.
#
# The summary is a plain Hash with string keys, so its canonical JSON (and therefore the
# evidence digest) is the same whether it was just built or read back from the store.
require 'digest'
require 'json'
require 'time'

module InfernoPlatformTemplate
  module ResultsBoard
    class SummaryBuilder
      class NotPublishable < StandardError; end

      SCHEMA_VERSION = 1
      OUTCOMES = %w[pass fail error skip omit not_run].freeze
      # Inferno result values and the board outcome each counts as. A cancelled test did
      # not complete, so it counts as not run; wait and running refuse the publish.
      OUTCOME_MAP = {
        'pass' => 'pass', 'fail' => 'fail', 'error' => 'error', 'skip' => 'skip', 'omit' => 'omit',
        'cancel' => 'not_run'
      }.freeze
      IN_PROGRESS_RESULTS = %w[wait running].freeze
      IN_PROGRESS_RUNS = %w[queued running waiting cancelling].freeze

      def self.canonical_json(value)
        JSON.generate(sort_keys(value))
      end

      def self.digest(summary)
        Digest::SHA256.hexdigest(canonical_json(summary))
      end

      def self.sort_keys(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_s, sort_keys(item)] }.sort.to_h
        when Array then value.map { |item| sort_keys(item) }
        else value
        end
      end

      # The summary of a session's current results. Raises NotPublishable with a message
      # fit to show the publisher.
      def from_session(session_id)
        session = Inferno::Repositories::TestSessions.new.find(session_id)
        raise NotPublishable, 'This session could not be found.' if session.nil?

        suite = session.test_suite
        unless SuiteCatalog.publishable?(suite)
          raise NotPublishable, 'Results from this test suite cannot be published to the board.'
        end

        ensure_run_finished(session_id)
        rows = latest_test_rows(session_id)
        raise NotPublishable, 'This session has no test results to publish.' if rows.empty?
        if rows.each_value.any? { |row| IN_PROGRESS_RESULTS.include?(row[:result]) }
          raise NotPublishable, 'A test in this session is still running or waiting. Publish once it finishes.'
        end

        build(
          suite,
          options: declared_options(suite, session.suite_options),
          outcomes: rows.transform_values { |row| row[:result] },
          run_finished_at: rows.each_value.map { |row| row[:updated_at] }.max
        )
      end

      # The shared path for real sessions and the demo seed. outcomes maps a test's
      # database ID to an Inferno result value; tests absent from it are not run.
      def build(suite, outcomes:, run_finished_at:, options: [])
        info = SuiteCatalog.info(suite)
        raise NotPublishable, 'Results from this test suite cannot be published to the board.' if info.nil?

        tests = []
        groups = SuiteCatalog.reporting_groups(suite, options).map do |group|
          group_tests = SuiteCatalog.tests_in(group, options).map do |test|
            outcome = OUTCOME_MAP.fetch(outcomes[test.database_id.to_s].to_s, 'not_run')
            row = {
              'id' => test.id.to_s,
              'shortId' => SuiteCatalog.clean(test.short_id, 40),
              'title' => SuiteCatalog.clean(test.title),
              'groupShortId' => SuiteCatalog.clean(group.short_id, 40),
              'outcome' => outcome,
              'optional' => test.optional?
            }
            tests << row
            row
          end
          {
            'id' => group.id.to_s,
            'shortId' => SuiteCatalog.clean(group.short_id, 40),
            'title' => SuiteCatalog.clean(group.title),
            'required' => count(group_tests.reject { |row| row['optional'] }),
            'optional' => count(group_tests.select { |row| row['optional'] }),
            'run' => group_tests.any? { |row| row['outcome'] != 'not_run' }
          }
        end
        raise NotPublishable, 'This session has no test results to publish.' if tests.none? { |row| row['outcome'] != 'not_run' }

        required = tests.reject { |row| row['optional'] }
        full = required.any? && required.none? { |row| row['outcome'] == 'not_run' }
        info.merge(
          'schema' => SCHEMA_VERSION,
          'suiteOptions' => options.map { |option| { 'id' => option.id.to_s, 'value' => option.value.to_s } },
          'runFinishedAt' => run_finished_at.utc.iso8601,
          'scope' => full ? 'full_suite' : 'partial',
          'totals' => { 'required' => count(required), 'optional' => count(tests.select { |row| row['optional'] }) },
          'groups' => groups,
          'notRunGroups' => groups.reject { |group| group['run'] }.map { |group| group.slice('shortId', 'title') },
          'tests' => tests
        )
      end

      private

      def count(rows)
        OUTCOMES.to_h { |outcome| [outcome, rows.count { |row| row['outcome'] == outcome }] }
      end

      def ensure_run_finished(session_id)
        status = Inferno::Repositories::TestRuns::Model
          .where(test_session_id: session_id)
          .order(Sequel.desc(:updated_at))
          .get(:status)
        raise NotPublishable, 'This session has no test results to publish.' if status.nil?
        return unless IN_PROGRESS_RUNS.include?(status)

        raise NotPublishable, 'The latest run in this session has not finished. Publish once it completes.'
      end

      # The current result per test, outcome columns only. Ordered oldest first, so the
      # last row seen for a test is its current result (Inferno's own rule: the latest
      # updated_at wins).
      def latest_test_rows(session_id)
        Inferno::Repositories::Results::Model
          .where(test_session_id: session_id)
          .exclude(test_id: nil)
          .select(:test_id, :result, :updated_at)
          .order(:updated_at)
          .naked
          .each_with_object({}) { |row, latest| latest[row[:test_id].to_s] = row }
      end

      # Only options the suite declares, with one of their declared values: the session row
      # is user-supplied, and its values become part of a public entry.
      def declared_options(suite, selected)
        (selected || []).select do |option|
          declared = suite.suite_options.find { |candidate| candidate.id.to_s == option.id.to_s }
          declared&.list_options&.any? { |choice| choice[:value].to_s == option.value.to_s }
        end
      end
    end
  end
end
