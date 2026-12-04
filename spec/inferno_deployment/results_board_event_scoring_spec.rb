require_relative 'support/results_board_event_support'

RSpec.describe InfernoPlatformTemplate::ResultsBoard::EventScoring, :results_board do
  let(:points) { RB::EventConfig::SCORING_DEFAULTS }
  let(:suite) { ps_suite }

  def section(code: nil, title: nil, entry: [{ 'reference' => 'urn:uuid:1' }], **rest)
    value = { 'entry' => entry }.merge(rest.transform_keys(&:to_s))
    value['code'] = { 'coding' => [{ 'system' => ResultsBoardEventSupport::SECTION_SYSTEM, 'code' => code }] } if code
    value['title'] = title if title
    value
  end

  def bundle(sections, entries = [{ 'fullUrl' => 'urn:uuid:1', 'resource' => { 'resourceType' => 'Basic', 'id' => 'b1' } }])
    { 'resourceType' => 'Bundle', 'type' => 'document',
      'entry' => [{ 'fullUrl' => 'urn:uuid:c', 'resource' => { 'resourceType' => 'Composition', 'section' => sections } }] +
                 entries }
  end

  def facts_for(path_key, outcomes: {}, warned: Set.new, infra: Set.new, document: test_document)
    path = path_spec(path_key)
    tests = described_class.path_tests(suite, path)
    by_id = tests.to_h { |row| [row[:test].id.to_s, 'pass'] }
    outcomes.each do |segment, result|
      row = tests.find { |candidate| described_class.last_segment(candidate[:test]) == segment }
      by_id[row[:test].id.to_s] = result
    end
    described_class.path_facts(suite, path, outcomes: by_id, warned: warned, infra: infra, document: document)
  end

  def not_run(path_key)
    described_class.path_facts(suite, path_spec(path_key), outcomes: {})
  end

  def test_id(path_key, segment)
    described_class.path_tests(suite, path_spec(path_key))
                   .find { |row| described_class.last_segment(row[:test]) == segment }[:test].id.to_s
  end

  describe 'sections' do
    it 'counts distinct populated sections by code, falling back to title, collapsing untitled ones' do
      keys = described_class.populated_section_keys(bundle([
        section(code: 'a'), section(code: 'a', title: 'Again'), section(code: 'b'),
        section(title: ' Social  History '), section(title: 'social history'),
        section, section
      ]))
      expect(keys).to contain_exactly("#{ResultsBoardEventSupport::SECTION_SYSTEM}|a",
                                      "#{ResultsBoardEventSupport::SECTION_SYSTEM}|b", 'title:social history', 'untitled')
    end

    it 'counts a section only when an entry reference resolves inside the Bundle' do
      entries = [{ 'fullUrl' => 'http://server.example/fhir/Condition/c9', 'resource' => { 'resourceType' => 'Condition', 'id' => 'c9' } },
                 { 'resource' => { 'resourceType' => 'Basic', 'id' => 'rel' } }]
      keys = described_class.populated_section_keys(bundle([
        section(code: 'full', entry: [{ 'reference' => 'http://server.example/fhir/Condition/c9' }]),
        section(code: 'relative', entry: [{ 'reference' => 'Basic/rel' }]),
        section(code: 'empty', entry: [], emptyReason: { 'text' => 'No information' }),
        section(code: 'display', entry: [{ 'display' => 'A condition' }]),
        section(code: 'dangling', entry: [{ 'reference' => 'urn:uuid:missing' }]),
        section(code: 'none', entry: nil)
      ], entries))
      expect(keys.map { |key| key.split('|').last }).to contain_exactly('full', 'relative')
    end

    it 'caps section points and keeps only IG-named section codes, never document titles' do
      names = { "#{ResultsBoardEventSupport::SECTION_SYSTEM}|s1" => 'First section' }
      breakdown = described_class.sections_breakdown(test_document(sections: 12), points, names)
      expect(breakdown).to include('count' => 12, 'points' => 100, 'cap' => 100, 'perSection' => 10, 'other' => 11)
      expect(breakdown['known']).to eq([{ 'code' => "#{ResultsBoardEventSupport::SECTION_SYSTEM}|s1", 'name' => 'First section' }])
      expect(JSON.generate(breakdown)).not_to include('Section 2')
    end

    it 'reads the IG section names from the kit metadata' do
      expect(described_class.section_names.values).to include(a_string_matching(/Problems/))
      expect(described_class.section_names.keys).to all(start_with('http://loinc.org|'))
    end
  end

  describe 'paths and the gate' do
    it 'scores the highest-value path whose required tests all passed' do
      generated_failed = facts_for('generated', outcomes: { 'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid' => 'fail' })
      result = described_class.score([generated_failed, facts_for('retrieved'), facts_for('pasted')], points)
      expect(result['state']).to eq('scored')
      expect(result['path']).to eq('retrieved')
      expect(result['breakdown']['base']).to eq(40)
      expect(result['breakdown']['paths']).to eq([{ 'path' => 'generated', 'outcome' => 'failed' },
                                                  { 'path' => 'retrieved', 'outcome' => 'passed' },
                                                  { 'path' => 'pasted', 'outcome' => 'passed' }])
      expect(described_class.score([facts_for('generated'), facts_for('pasted')], points)['path']).to eq('generated')
    end

    it 'makes any failed or errored required test in the path worth 0, state failed' do
      result = described_class.score(
        [facts_for('pasted', outcomes: { 'suite_au_ps_bundle_instance_au_ps_composition_subject_subject_ms_elements' => 'error' })],
        points
      )
      expect(result).to include('state' => 'failed', 'score' => 0, 'path' => 'pasted')
    end

    it 'ignores failures in optional tests and optional groups, and skips' do
      result = described_class.score([facts_for('pasted', outcomes: {
        'suite_au_ps_bundle_instance_au_ps_composition_optional_sections_optional_sections_entry_profiles' => 'fail',
        'suite_au_ps_bundle_instance_au_ps_composition_custodian_custodian_ms_elements' => 'fail',
        'suite_au_ps_bundle_instance_au_ps_composition_attester_attester_party_ms_elements' => 'skip'
      })], points)
      expect(result['state']).to eq('scored')
    end

    it 'treats a path with required tests not run as incomplete, not passed' do
      facts = facts_for('generated', outcomes: { 'suite_generate_au_ps_using_ips_summary_validation_tests_au_ps_composition_subject_subject_ms_elements' => 'not_run' })
      expect(facts.reason).to eq('incomplete')
      expect(described_class.score([facts], points)['state']).to eq('failed')
    end

    it 'is not_validated, worth nothing, when the bundle validation test was omitted or every other test omitted' do
      valid = 'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid'
      omitted = facts_for('generated', outcomes: { valid => 'omit' })
      expect(omitted.reason).to eq('not_validated')
      expect(described_class.score([omitted], points)).to include('state' => 'not_validated', 'score' => 0)

      # The acquisition passed and every other required test was omitted.
      path = path_spec('generated')
      tests = described_class.path_tests(suite, path)
      all_omit = tests.to_h do |row|
        [row[:test].id.to_s, described_class.last_segment(row[:test]).match?(path[:acquisition]) ? 'pass' : 'omit']
      end
      facts = described_class.path_facts(suite, path, outcomes: all_omit, document: test_document(sections: 10))
      expect(described_class.score([facts], points)).to include('state' => 'not_validated', 'score' => 0)
    end

    it 'blocks any other required omit or skip unless the allowlist names it' do
      segment = 'suite_generate_au_ps_using_ips_summary_validation_tests_au_ps_bundle_must_support_conformance_bundle_must_support_populated'
      %w[omit skip].each do |outcome|
        facts = facts_for('generated', outcomes: { segment => outcome })
        expect(facts.unchecked).to eq([test_id('generated', segment)])
        expect(described_class.score([facts], points)['state']).to eq('not_validated')
      end

      allowed = facts_for('generated', outcomes: {
        'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid_ips' => 'omit',
        'suite_generate_au_ps_using_ips_summary_validation_tests_au_ps_composition_author_author_ms_elements' => 'omit',
        'suite_generate_au_ps_using_ips_summary_validation_tests_au_ps_composition_author_author_ms_subelements' => 'omit',
        'suite_generate_au_ps_using_ips_summary_validation_tests_au_ps_composition_author_author_ms_identifier_slices' => 'omit',
        'suite_generate_au_ps_using_ips_summary_validation_tests_au_ps_composition_subject_subject_ms_subelements_populated' => 'omit'
      })
      expect(described_class.score([allowed], points)['state']).to eq('scored')
      expect(RB::EventScoring::OMIT_ALLOWED.keys.size).to eq(5)
    end

    it 'is not_validated when the validation result is from a different run than the document' do
      path = path_spec('generated')
      outcomes = described_class.path_tests(suite, path).to_h { |row| [row[:test].id.to_s, 'pass'] }
      facts = described_class.path_facts(suite, path, outcomes: outcomes, document: test_document, same_run: false)
      expect(described_class.score([facts], points)['state']).to eq('not_validated')
    end

    it 'prefers the scored path over a not_validated one' do
      valid = 'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid'
      result = described_class.score([facts_for('generated', outcomes: { valid => 'omit' }), facts_for('pasted')], points)
      expect(result).to include('state' => 'scored', 'path' => 'pasted')
      expect(result['breakdown']['paths']).to include({ 'path' => 'generated', 'outcome' => 'not_validated' })
    end

    it 'is unscored_retry when every failure in a path is an infrastructure failure' do
      valid = 'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid'
      infra = facts_for('generated', outcomes: { valid => 'error' }, infra: Set[test_id('generated', valid)])
      expect(described_class.score([infra], points)).to include('state' => 'unscored_retry', 'score' => 0)

      mixed = facts_for('generated', outcomes: { valid => 'error', "#{valid}_ips" => 'fail' },
                                     infra: Set[test_id('generated', valid)])
      expect(described_class.score([mixed], points)['state']).to eq('failed')
    end
  end

  describe 'must-support coverage' do
    it 'counts kit must-support tests that passed with no kit warning, out of all of them' do
      ms_tests = described_class.path_tests(suite, path_spec('generated')).select { |row| described_class.must_support?(row[:test]) }
      expect(ms_tests.size).to eq(17)
      optional = 'suite_generate_au_ps_using_ips_summary_validation_tests_au_ps_composition_must_support_conformance_composition_optional_ms_populated'
      facts = facts_for('generated', outcomes: {
        'suite_generate_au_ps_using_ips_summary_validation_tests_au_ps_composition_custodian_custodian_ms_elements' => 'skip'
      }, warned: Set[test_id('generated', optional)])
      breakdown = described_class.score([facts], points)['breakdown']['mustSupport']
      expect(breakdown).to eq('measure' => 'kit_tests', 'passedWithData' => 15, 'total' => 17, 'max' => 60, 'points' => 52)
    end
  end

  describe 'standings' do
    let(:teams) { [{ id: 1, organisation: 'A' }, { id: 2, organisation: 'B' }, { id: 3, organisation: 'C' }] }
    let(:t0) { Time.now - 10_000 }

    def attempt(id, team, state, score, minutes)
      { id: id, team_id: team, state: state, score: score, submitted_at: t0 + (minutes * 60) }
    end

    it 'keeps the best score: later lower, failed and unscored attempts never lower a team' do
      rows = described_class.standings(teams, [
        attempt(1, 1, 'scored', 150, 0), attempt(2, 1, 'scored', 90, 10), attempt(3, 1, 'failed', 0, 20),
        attempt(4, 1, 'unscored_retry', 0, 30)
      ])
      a = rows.find { |row| row[:team][:id] == 1 }
      expect(a[:best][:id]).to eq(1)
      expect(a[:latest][:state]).to eq('unscored_retry')
      expect(a[:rank]).to eq(1)
    end

    it 'breaks a tie by who reached the score first, and leaves teams without a scored attempt unranked' do
      rows = described_class.standings(teams, [
        attempt(1, 2, 'scored', 100, 5), attempt(2, 1, 'scored', 100, 40), attempt(3, 1, 'scored', 100, 60),
        attempt(4, 3, 'failed', 0, 1)
      ])
      expect(rows.map { |row| [row[:team][:id], row[:rank]] }).to eq([[2, 1], [1, 2], [3, nil]])
      expect(rows[1][:best][:id]).to eq(2)
    end
  end
end
