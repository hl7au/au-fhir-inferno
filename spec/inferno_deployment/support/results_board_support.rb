require_relative '../../../lib/inferno_platform_template/results_board'
require_relative '../../../lib/inferno_platform_template/results_board/demo_seed'

# Top level, as in result_duration_spec.rb: constants inside the included module are not
# visible lexically from the example groups.
RB = InfernoPlatformTemplate::ResultsBoard
# Planted in every session field the board must never copy.
BOARD_SECRET = 'MARKER-s3cr3t-b34r3r-T0K3N'.freeze

# Shared set-up for the results board specs: real sessions, runs and results written
# through Inferno's own repositories, so the summary builder reads them the way it does in
# production.
module ResultsBoardSupport
  ORIGIN = 'http://example.org'.freeze

  def board_suite(id = 'au_core_v200')
    Inferno::Repositories::TestSuites.new.find(id)
  end

  def board_tests(suite_id = 'au_core_v200')
    suite = board_suite(suite_id)
    RB::SuiteCatalog.reporting_groups(suite).flat_map { |group| RB::SuiteCatalog.tests_in(group) }
  end

  # A session on suite_id whose current results are outcomes (test => Inferno result).
  # Every free-text column, input, output, message, request and header carries SECRET.
  def board_session(suite_id: 'au_core_v200', outcomes: nil, run_status: 'done', secret: BOARD_SECRET)
    session = Inferno::Repositories::TestSessions.new.create(test_suite_id: suite_id)
    Inferno::Repositories::SessionData.new.save(test_session_id: session.id, name: 'bearer_token',
                                                value: "Bearer #{secret}", type: 'text')
    Inferno::Repositories::SessionData.new.save(test_session_id: session.id, name: 'url',
                                                value: "https://ehr.example/fhir/#{secret}", type: 'text')
    run = Inferno::Repositories::TestRuns.new.create(test_session_id: session.id, test_suite_id: suite_id,
                                                     status: run_status)
    outcomes ||= board_tests(suite_id).first(3).to_h { |test| [test, 'pass'] }
    outcomes.each { |test, result| board_result(session, run, test, result, secret) }
    session
  end

  def board_result(session, run, test, result, secret = BOARD_SECRET)
    request = Inferno::Entities::Request.new(
      verb: 'get', url: "https://ehr.example/fhir/Patient?identifier=#{secret}", direction: 'outgoing',
      status: 200, name: 'search', request_body: secret, response_body: %({"note":"#{secret}"}),
      test_session_id: session.id,
      headers: [{ type: 'request', name: 'Authorization', value: "Bearer #{secret}" },
                { type: 'response', name: 'X-Echo', value: secret }]
    )
    Inferno::Repositories::Results.new.create(
      test_session_id: session.id, test_run_id: run.id, test_id: test.id, result: result,
      result_message: "Message with #{secret}",
      input_json: JSON.generate([{ name: 'url', value: "https://ehr.example/#{secret}" }]),
      output_json: JSON.generate([{ name: 'patient_ids', value: secret }]),
      messages: [{ type: 'error', message: "Detail #{secret}" }],
      requests: [request]
    )
  end

  def board_limiter(**overrides)
    instance_double(RB::Limiter, { admit_publish: :ok, admit_preview: :ok, admit_withdraw: :ok,
                                   disabled?: false }.merge(overrides))
  end

  def consent
    { publicDisplay: true, notCertification: true, testDataOnly: true }
  end

  def declaration(**overrides)
    { organisation: 'Synthetic Vendor Test', product: 'Test EMR (demo)', productVersion: '1.0' }.merge(overrides)
  end

  # board_post(app, path, sessionId: 'x') or board_post(app, path, { ... }, origin: 'y').
  def board_post(app, path, payload = nil, origin: ORIGIN, **fields)
    Rack::MockRequest.new(app).post(path, 'CONTENT_TYPE' => 'application/json', 'HTTP_ORIGIN' => origin,
                                          input: JSON.generate(payload || fields))
  end

  def board_get(app, path)
    Rack::MockRequest.new(app).get(path)
  end

  # Every key in a parsed JSON document, at any depth.
  def all_keys(value)
    case value
    when Hash then value.keys + value.values.flat_map { |item| all_keys(item) }
    when Array then value.flat_map { |item| all_keys(item) }
    else []
    end
  end
end

RSpec.configure do |config|
  config.include ResultsBoardSupport, :results_board
  config.before(:each, :results_board) do
    RB::Schema.ensure!
    # .env sets INFERNO_HOST; board URLs in specs come from the mock request unless a spec
    # passes public_origin to the middleware itself.
    allow(RB::Origin).to receive(:configured).and_return(nil)
  end
end
