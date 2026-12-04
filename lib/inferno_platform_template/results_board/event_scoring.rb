# Event scoring for the AU PS track. Pure functions over facts: which tests in each AU PS
# path passed, which kit must-support tests passed with every element present, which
# failures were infrastructure, and the document itself. EventEvidence builds the facts
# from a real session; the demo seed builds them from synthetic outcomes through the same
# path_facts, so seeded scores are computed, not typed in.
#
# THE RULES (points come from the event file; defaults in EventConfig::SCORING_DEFAULTS)
#
# Path and base. The AU PS kit has three ways to obtain a document, each a top-level
# group: $summary on the live endpoint (generated, 60), a fetch from the live endpoint
# (retrieved, 40: the Bundle URL group, and the Bundle instance group when it read the
# Bundle by ID from the server), and a pasted bundle (pasted, 10). A path ran when its
# acquisition test has a pass, fail or error. The scored path is the highest-value path
# that ran and passed the gate; with none, the attempt is failed or unscored_retry.
#
# Gate. A path passes when every required test in its group has a result, none failed or
# errored, its AU PS Bundle validation test (VALIDATION_TEST) passed, and no other required
# test was omitted or skipped unless OMIT_ALLOWED names it. Required means the test is not
# optional and sits in no optional group (custodian, attester and undefined sections are
# optional groups in the kit, so their skips never matter). The kit omits its validation
# test when "AU PS Bundle Validation" is unticked in its "Validate Against" input, so an
# omit is not a pass: a path that ran without validating its document is not_validated,
# worth nothing, and never replaces a team's best.
#
# Unscored. When no path passed and every failed or errored required test in some path
# that ran is explained by an infrastructure failure (EventEvidence::INFRASTRUCTURE), the
# attempt is unscored_retry: worth nothing, never a team's best, shown so the team retries.
#
# Sections. +per_section for each distinct populated Composition section, up to
# sections_cap. Distinct by the section's first coding with both system and code, else by
# its title (trimmed, case-folded), and every section with neither counts as one.
# Populated means at least one entry.reference that resolves to a resource in the Bundle,
# by fullUrl or by the relative ResourceType/id form; an emptyReason, a display-only entry
# or a dangling reference does not count.
#
# Must-support coverage. The kit reports its must-support checks as distinct tests (the
# MUST_SUPPORT_TEST ids below: bundle, composition, subject, author, custodian and
# attester). A check counts when it passed and the kit recorded no warning or error
# message on it: the kit passes these tests when only optional must-support elements are
# missing and says so with a warning, so a bare pass is not "with data". A skip (no
# custodian, no attester) does not count. Points = must_support_max x counted / total,
# rounded down.
#
# Standing. A team's standing is its best scored attempt; ties go to the team that reached
# that score first. Failed and unscored attempts score nothing and never lower a standing.
require 'set'
require 'yaml'

module InfernoPlatformTemplate
  module ResultsBoard
    module EventScoring
      PATHS = [
        { key: 'generated', group: 'suite_generate_au_ps_using_ips_summary_validation_tests',
          acquisition: /bundle_generate\z/ },
        { key: 'retrieved', group: 'suite_retrieve_au_ps_bundle_validation_tests', acquisition: /bundle_retrieve\z/ },
        { key: 'pasted', group: 'suite_au_ps_bundle_instance', acquisition: /bundle_provide\z/ }
      ].freeze
      PATH_ORDER = %w[generated retrieved pasted].freeze

      # The kit's must-support test ids, matched on the last segment of the test id (for
      # example ..._composition_mandatory_ms_populated, ..._bundle_must_support_populated,
      # ..._custodian_ms_identifier_slices). 17 per path in au_ps_inferno 1.1.0.
      MUST_SUPPORT_TEST = /(?:must_support|_ms_)/
      MUST_SUPPORT_MEASURE = 'kit_tests'.freeze

      # The test that validates the path's document against the AU PS Bundle profile
      # (au_ps_inferno 1.1.0 BundleIsValidClass). Its outcome must be pass for the path to
      # score: the kit omits it when AU PS Bundle Validation is not ticked.
      VALIDATION_TEST = /bundle_validation_bundle_valid\z/

      # Required tests in a scored path that may be omitted or skipped without blocking the
      # gate, matched on the end of the test id's last segment. Every other required omit
      # or skip makes the attempt not_validated. Read from au_ps_inferno 1.1.0; check this
      # list when the kit moves.
      OMIT_ALLOWED = {
        # IpsBundleIsValidClass omits unless "IPS Bundle Validation" is ticked, and the
        # input defaults to AU PS validation only. IPS validation is extra to the AU PS
        # validation the gate requires.
        'bundle_validation_bundle_valid_ips' => /bundle_validation_bundle_valid_ips\z/,
        # The author checks omit when Composition.author resolves to a Device
        # (author_and_device_resource?), which the IG allows; the sub-element check also
        # omits when the author's type defines no complex Must Support element, and the
        # identifier slice check when the author's type defines no Must Support identifier
        # slice (for example RelatedPerson).
        'author_ms_elements' => /_author_author_ms_elements\z/,
        'author_ms_subelements' => /_author_author_ms_subelements\z/,
        'author_ms_identifier_slices' => /_author_author_ms_identifier_slices\z/,
        # Omits when the subject's type defines no complex Must Support element
        # (ms_sub_elements_populated_message), a fact of the profile, not of the document.
        'subject_ms_subelements_populated' => /_subject_subject_ms_subelements_populated\z/
      }.freeze

      STATES = %w[scored failed not_validated unscored_retry].freeze
      PASSING = %w[pass].freeze

      # Facts for one path. outcomes, warned and infra are keyed by test id. validated: the
      # validation test passed in the same run that obtained the document. unchecked: ids of
      # required tests omitted or skipped outside OMIT_ALLOWED.
      # endpoint_origin: the tested server's origin, in memory for EventDocument's leak check;
      # never stored or returned.
      PathFacts = Struct.new(:key, :group_id, :ran, :complete, :failed, :errored, :infra, :validated, :unchecked,
                             :ms_total, :ms_with_data, :counts, :document, :document_source, :endpoint_origin,
                             keyword_init: true) do
        def passed_gate?
          ran && complete && failed.empty? && errored.empty? && checked?
        end

        # The document was validated and every required check ran.
        def checked?
          validated && unchecked.empty?
        end

        def reason
          return 'passed' if passed_gate?
          return 'infrastructure' if infra
          return 'incomplete' unless complete
          return 'failed' unless failed.empty? && errored.empty?

          'not_validated'
        end
      end

      module_function

      # [{ test:, required: }] for every test under a path's top-level group, in order.
      def path_tests(suite, path)
        group = suite.groups.find { |candidate| candidate.id.to_s.split('-').last == path[:group] }
        return [] if group.nil?

        walk(group, group.optional?)
      end

      def walk(runnable, optional_above)
        own = runnable.respond_to?(:tests) ? runnable.tests : []
        tests = own.map { |test| { test: test, required: !(optional_above || test.optional?) } }
        tests + runnable.groups.flat_map { |group| walk(group, optional_above || group.optional?) }
      end

      def last_segment(test)
        test.id.to_s.split('-').last
      end

      def must_support?(test)
        last_segment(test).match?(MUST_SUPPORT_TEST)
      end

      def validation_test?(test)
        last_segment(test).match?(VALIDATION_TEST)
      end

      def omit_allowed?(test)
        segment = last_segment(test)
        OMIT_ALLOWED.each_value.any? { |pattern| segment.match?(pattern) }
      end

      # outcomes: test id => board outcome (pass fail error skip omit not_run).
      # warned: test ids whose run recorded a warning or error message.
      # infra: test ids whose failure is an infrastructure failure.
      # document: the parsed Bundle (a Hash) this path obtained, or nil.
      # document_source: server_read when the Bundle instance group read its Bundle from the
      # server by ID (scored as retrieved).
      # same_run: the validation test's result is from the run that obtained the document
      # (scratch, which carries the Bundle between tests, lasts one run).
      def path_facts(suite, path, outcomes:, warned: Set.new, infra: Set.new, document: nil, document_source: nil,
                     same_run: true, endpoint_origin: nil)
        tests = path_tests(suite, path)
        acquisition = tests.find { |row| last_segment(row[:test]).match?(path[:acquisition]) }
        outcome = ->(row) { outcomes.fetch(row[:test].id.to_s, 'not_run') }
        required = tests.select { |row| row[:required] }
        failed = required.select { |row| outcome.call(row) == 'fail' }.map { |row| row[:test].id.to_s }
        errored = required.select { |row| outcome.call(row) == 'error' }.map { |row| row[:test].id.to_s }
        broken = failed + errored
        validation = required.find { |row| validation_test?(row[:test]) }
        unchecked = required.select { |row| %w[omit skip].include?(outcome.call(row)) }
                            .reject { |row| row.equal?(validation) || omit_allowed?(row[:test]) }
                            .map { |row| row[:test].id.to_s }
        ms = tests.select { |row| must_support?(row[:test]) }
        key = path[:key]
        key = 'retrieved' if key == 'pasted' && document_source == 'server_read'
        PathFacts.new(
          key: key, group_id: path[:group],
          ran: !acquisition.nil? && %w[pass fail error].include?(outcome.call(acquisition)),
          complete: required.none? { |row| outcome.call(row) == 'not_run' },
          failed: failed, errored: errored,
          infra: broken.any? && broken.all? { |id| infra.include?(id) },
          validated: !validation.nil? && outcome.call(validation) == 'pass' && same_run,
          unchecked: unchecked,
          ms_total: ms.size,
          ms_with_data: ms.count { |row| outcome.call(row) == 'pass' && !warned.include?(row[:test].id.to_s) },
          counts: SummaryBuilder::OUTCOMES.to_h { |name| [name, required.count { |row| outcome.call(row) == name }] },
          document: document, document_source: document_source, endpoint_origin: endpoint_origin
        )
      end

      # The attempt's result: state, path, score and breakdown (string keys, stored as
      # JSON). facts: PathFacts for every path; points: the event's scoring hash.
      def score(facts, points, section_names: EventScoring.section_names)
        ran = facts.select(&:ran)
        passing = ran.select(&:passed_gate?)
        paths = ran.sort_by { |fact| -value(fact, points) }
                   .map { |fact| { 'path' => fact.key, 'outcome' => fact.reason } }
        best = passing.max_by { |fact| [value(fact, points), -PATH_ORDER.index(fact.key)] }

        if best.nil?
          shown = ran.max_by { |fact| [value(fact, points), -PATH_ORDER.index(fact.key)] }
          state =
            if ran.any?(&:infra) then 'unscored_retry'
            elsif ran.any? { |fact| fact.reason == 'not_validated' } then 'not_validated'
            else 'failed'
            end
          return {
            'state' => state, 'path' => shown&.key, 'score' => 0, 'scoredFacts' => shown,
            'breakdown' => { 'base' => 0, 'sections' => nil, 'mustSupport' => nil, 'total' => 0,
                             'counts' => shown&.counts, 'paths' => paths }
          }
        end

        sections = sections_breakdown(best.document, points, section_names)
        must_support = must_support_breakdown(best, points)
        base = value(best, points)
        {
          'state' => 'scored', 'path' => best.key, 'score' => base + sections['points'] + must_support['points'],
          'scoredFacts' => best,
          'breakdown' => {
            'base' => base, 'sections' => sections, 'mustSupport' => must_support,
            'total' => base + sections['points'] + must_support['points'],
            'counts' => best.counts, 'paths' => paths
          }
        }
      end

      def value(fact, points)
        points.fetch(fact.key, 0)
      end

      def must_support_breakdown(fact, points)
        max = points.fetch('must_support_max')
        awarded = fact.ms_total.zero? ? 0 : (max * fact.ms_with_data) / fact.ms_total
        {
          'measure' => MUST_SUPPORT_MEASURE, 'passedWithData' => fact.ms_with_data, 'total' => fact.ms_total,
          'max' => max, 'points' => awarded
        }
      end

      def sections_breakdown(document, points, section_names = {})
        keys = populated_section_keys(document)
        per = points.fetch('per_section')
        cap = points.fetch('sections_cap')
        known = keys.select { |key| section_names.key?(key) }
        {
          'count' => keys.size, 'perSection' => per, 'cap' => cap, 'points' => [keys.size * per, cap].min,
          # Only codes the IG names are kept, never a title or code the document made up:
          # the breakdown is stored for every attempt, shared document or not.
          'known' => known.sort.map { |key| { 'code' => key, 'name' => section_names[key] } },
          'other' => keys.size - known.size
        }
      end

      # The distinct populated sections of a document, as keys: "system|code", "title:<text>"
      # or "untitled".
      def populated_section_keys(document)
        composition = composition(document)
        return [] if composition.nil?

        index = resource_index(document)
        Array(composition['section']).each_with_object(Set.new) do |section, keys|
          next unless section.is_a?(Hash) && populated?(section, index)

          keys << section_key(section)
        end.to_a
      end

      def composition(document)
        return nil unless document.is_a?(Hash) && document['resourceType'] == 'Bundle'

        first = Array(document['entry']).first
        resource = first.is_a?(Hash) ? first['resource'] : nil
        resource.is_a?(Hash) && resource['resourceType'] == 'Composition' ? resource : nil
      end

      def section_key(section)
        coding = Array(section.dig('code', 'coding')).find do |candidate|
          candidate.is_a?(Hash) && candidate['system'].is_a?(String) && !candidate['system'].empty? &&
            candidate['code'].is_a?(String) && !candidate['code'].empty?
        end
        return "#{coding['system']}|#{coding['code']}" if coding

        title = section['title'].is_a?(String) ? section['title'].strip.downcase.squeeze(' ') : ''
        title.empty? ? 'untitled' : "title:#{title}"
      end

      def populated?(section, index)
        Array(section['entry']).any? do |entry|
          entry.is_a?(Hash) && entry['reference'].is_a?(String) && index.include?(entry['reference'].strip)
        end
      end

      # Every way an entry reference may name a resource in this Bundle: its fullUrl, and
      # ResourceType/id.
      def resource_index(document)
        Array(document['entry']).each_with_object(Set.new) do |entry, index|
          next unless entry.is_a?(Hash)

          index << entry['fullUrl'] if entry['fullUrl'].is_a?(String) && !entry['fullUrl'].empty?
          resource = entry['resource']
          next unless resource.is_a?(Hash) && resource['resourceType'].is_a?(String) && resource['id'].is_a?(String)

          index << "#{resource['resourceType']}/#{resource['id']}"
        end
      end

      # "system|code" => the IG's short name for each section the AU PS IG defines, read
      # from the kit's own generated metadata so no section code is written here by hand.
      def section_names
        @section_names ||= begin
          spec = Gem.loaded_specs['au_ps_inferno']
          files = spec ? Dir[File.join(spec.full_gem_path, 'lib/au_ps_inferno/generated/*/composition_metadata.yaml')] : []
          files.sort.each_with_object({}) do |file, names|
            data = YAML.safe_load(File.read(file), permitted_classes: [Symbol], aliases: true)
            Array(data[:composition_sections]).each do |section|
              next unless section[:code].is_a?(String)

              names["http://loinc.org|#{section[:code]}"] ||= section[:short].to_s.sub(/\APatient Summary /, '')
            end
          end.freeze
        rescue StandardError
          {}.freeze
        end
      end

      # Ranks teams. teams: rows with :id; attempts: rows with :team_id, :state, :score,
      # :submitted_at, :id (every attempt, or at least each team's best and latest);
      # counts: team id => attempts made, when attempts is not all of them. Returns one hash
      # per team (:team, :best, :latest, :attempt_count, :rank), ranked teams first in rank
      # order, then teams with no scored attempt (rank nil) by name.
      def standings(teams, attempts, counts: nil)
        by_team = attempts.group_by { |attempt| attempt[:team_id] }
        rows = teams.map do |team|
          mine = (by_team[team[:id]] || []).sort_by { |attempt| [attempt[:submitted_at], attempt[:id]] }
          scored = mine.select { |attempt| attempt[:state] == 'scored' }
          top = scored.map { |attempt| attempt[:score] }.max
          best = top && scored.find { |attempt| attempt[:score] == top }
          { team: team, best: best, latest: mine.last,
            attempt_count: counts ? counts.fetch(team[:id], 0) : mine.size }
        end
        ranked, unranked = rows.partition { |row| row[:best] }
        ranked = ranked.sort_by { |row| [-row[:best][:score], row[:best][:submitted_at], row[:best][:id]] }
        ranked.each_with_index { |row, index| row[:rank] = index + 1 }
        unranked.each { |row| row[:rank] = nil }
        ranked + unranked.sort_by { |row| row[:team][:organisation].to_s.downcase }
      end
    end
  end
end
