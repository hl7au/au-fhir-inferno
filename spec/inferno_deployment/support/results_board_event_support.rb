require_relative 'results_board_support'
require_relative '../../../lib/inferno_platform_template/results_board/event_seed'

# Event-mode set-up: events built in memory with times around now, synthetic document
# Bundles with no clinical codes (sections are coded in an example.org system), and real
# AU PS sessions written through Inferno's repositories with a marker secret planted in
# every place the board must never copy.
module ResultsBoardEventSupport
  DOC_MARKER = 'Docmarker Synthetic'.freeze
  SECTION_SYSTEM = 'http://example.org/fhir/test-sections'.freeze

  def event_config(**overrides)
    now = Time.now
    data = {
      'id' => 'test-event', 'name' => 'Test track (synthetic)',
      'starts_at' => (now - 86_400).iso8601, 'ends_at' => (now + 86_400).iso8601,
      'suites' => %w[au_ps_v100 au_ps_v110_draft],
      'registration' => { 'code_required' => false }
    }.merge(overrides.transform_keys(&:to_s))
    RB::EventConfig.parse(data, 'test-event.yml')
  end

  def practice_event(now = Time.now)
    event_config(practice_ends: (now + 3600).iso8601, starts_at: (now + 7200).iso8601, ends_at: (now + 86_400).iso8601)
  end

  def events_hash(*events)
    events.to_h { |event| [event.id, event] }
  end

  # A document Bundle with `sections` sections, each holding one resolvable entry.
  def test_document(sections: 3, marker: DOC_MARKER, extra: {})
    patient = { 'resourceType' => 'Patient', 'id' => 'p1', 'name' => [{ 'text' => marker }] }
    entries = (1..sections).map do |index|
      { 'fullUrl' => "urn:uuid:00000000-0000-4000-8000-00000000000#{index}",
        'resource' => { 'resourceType' => 'Basic', 'id' => "b#{index}" } }
    end
    composition = {
      'resourceType' => 'Composition', 'id' => 'c1', 'status' => 'final', 'title' => 'Synthetic summary',
      'subject' => { 'reference' => 'Patient/p1' },
      'section' => (1..sections).map do |index|
        { 'title' => "Section #{index}", 'code' => { 'coding' => [{ 'system' => SECTION_SYSTEM, 'code' => "s#{index}" }] },
          'entry' => [{ 'reference' => "urn:uuid:00000000-0000-4000-8000-00000000000#{index}" }] }
      end
    }
    {
      'resourceType' => 'Bundle', 'id' => 'doc1', 'type' => 'document',
      'entry' => [{ 'fullUrl' => 'urn:uuid:c0000000-0000-4000-8000-000000000000', 'resource' => composition },
                  { 'fullUrl' => 'urn:uuid:p0000000-0000-4000-8000-000000000000', 'resource' => patient }] + entries
    }.merge(extra)
  end

  TESTED_BASE = 'https://ehr.example/fhir'.freeze

  # test_document as a server returns it: every fullUrl on the tested host, section entries
  # referenced in absolute and relative form, a Bundle.link carrying a token in its query,
  # and meta.source on the Bundle and on every resource.
  def hosted_document(sections: 3)
    doc = test_document(sections: sections)
    doc['link'] = [{ 'relation' => 'self', 'url' => "#{TESTED_BASE}/Bundle/doc1?access_token=#{BOARD_SECRET}" }]
    doc['meta'] = { 'source' => "#{TESTED_BASE}/#{BOARD_SECRET}", 'lastUpdated' => '2026-12-01T00:00:00Z' }
    doc['entry'].each do |entry|
      resource = entry['resource']
      entry['fullUrl'] = "#{TESTED_BASE}/#{resource['resourceType']}/#{resource['id']}"
      resource['meta'] = { 'source' => "#{TESTED_BASE}/source/#{BOARD_SECRET}" }
    end
    doc['entry'][0]['resource']['section'].each_with_index do |section, index|
      id = "b#{index + 1}"
      section['entry'] = [{ 'reference' => index.even? ? "#{TESTED_BASE}/Basic/#{id}" : "Basic/#{id}" }]
    end
    doc
  end

  def ps_suite(id = 'au_ps_v100')
    Inferno::Repositories::TestSuites.new.find(id)
  end

  def path_spec(key)
    RB::EventScoring::PATHS.find { |path| path[:key] == key }
  end

  # An AU PS session that ran one path. Every test in the path passes unless overridden in
  # outcomes (last id segment => result). The acquisition test records a request whose
  # response_body is `body` (generated, retrieved), or ran with it as its bundle_resource
  # input (pasted: in that result's input_json, and in session_data as core saves it).
  # Secrets go into inputs, messages, request URL, headers and request body.
  def event_session(path: 'generated', body: JSON.generate(test_document), suite_id: 'au_ps_v100', outcomes: {},
                    messages: {}, secret: BOARD_SECRET, extra_request_body: nil)
    suite = ps_suite(suite_id)
    session = Inferno::Repositories::TestSessions.new.create(test_suite_id: suite_id)
    data = Inferno::Repositories::SessionData.new
    data.save(test_session_id: session.id, name: 'bearer_token', value: "Bearer #{secret}", type: 'text')
    data.save(test_session_id: session.id, name: 'url', value: "https://ehr.example/fhir/#{secret}", type: 'text')
    data.save(test_session_id: session.id, name: 'bundle_resource', value: body, type: 'textarea') if path == 'pasted'
    run = Inferno::Repositories::TestRuns.new.create(test_session_id: session.id, test_suite_id: suite_id, status: 'done')
    acquisition = path_spec(path)[:acquisition]
    RB::EventScoring.path_tests(suite, path_spec(path)).each do |row|
      name = RB::EventScoring.last_segment(row[:test])
      requests = []
      if name.match?(acquisition) && path != 'pasted'
        requests << event_request(session, body, secret, name: path == 'generated' ? 'summary_operation' : nil)
      end
      requests << event_request(session, extra_request_body, secret, name: 'other') if extra_request_body && name.match?(acquisition)
      inputs = [{ name: 'url', value: "https://ehr.example/#{secret}" }]
      inputs << { name: 'bundle_resource', value: body, type: 'textarea' } if path == 'pasted' && name.match?(acquisition)
      Inferno::Repositories::Results.new.create(
        test_session_id: session.id, test_run_id: run.id, test_id: row[:test].id,
        result: outcomes.fetch(name, 'pass'),
        result_message: messages.fetch(name, "Result message with #{secret}"),
        input_json: JSON.generate(inputs),
        output_json: JSON.generate([{ name: 'ids', value: secret }]),
        messages: [{ type: 'info', message: "Detail #{secret}" }] + Array(messages["#{name}:messages"]),
        requests: requests
      )
    end
    session
  end

  def event_request(session, body, secret, name: nil)
    Inferno::Entities::Request.new(
      verb: 'get', url: "https://ehr.example/fhir/Patient/$summary?identifier=#{secret}", direction: 'outgoing',
      status: 200, name: name, request_body: "request body #{secret}", response_body: body,
      test_session_id: session.id,
      headers: [{ type: 'request', name: 'Authorization', value: "Bearer #{secret}" },
                { type: 'response', name: 'X-Echo', value: secret }]
    )
  end

  def event_middleware(events, clock: -> { Time.now }, limiter: board_limiter(admit_event: :ok))
    RB::Middleware.new(->(_env) { [404, {}, ['inner']] }, enabled: true, limiter: limiter, clock: clock,
                                                         events: events_hash(*(events.is_a?(Array) ? events : [events])))
  end

  def event_post(app, path, payload, token: nil, origin: ResultsBoardSupport::ORIGIN)
    env = { 'CONTENT_TYPE' => 'application/json', input: JSON.generate(payload) }
    env['HTTP_ORIGIN'] = origin if origin
    env['HTTP_AUTHORIZATION'] = "Bearer #{token}" if token
    Rack::MockRequest.new(app).post(path, env)
  end

  def event_get(app, path, token: nil)
    env = {}
    env['HTTP_AUTHORIZATION'] = "Bearer #{token}" if token
    Rack::MockRequest.new(app).get(path, env)
  end

  def register_team(app, event_id = 'test-event', organisation: 'Team Test (synthetic)', listed: true, **extra)
    response = event_post(app, "/board/api/events/#{event_id}/teams",
                          { organisation: organisation, product: 'Test Viewer (demo)', listed: listed,
                            consent: { notCertification: true, testDataOnly: true } }.merge(extra))
    JSON.parse(response.body).merge('status' => response.status)
  end

  def every_board_row
    db = Inferno::Application['db.connection']
    db.tables.select { |table| table.to_s.start_with?('board_') }.flat_map { |table| db[table].all }
  end

  def png_bytes
    RB::PlaceholderPng.new(20, 10, [255, 255, 255]).text(1, 1, 'S', [0, 0, 0], scale: 1).to_png
  end
end

RSpec.configure do |config|
  config.include ResultsBoardEventSupport, :results_board
end
