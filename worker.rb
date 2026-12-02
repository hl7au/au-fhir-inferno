require 'inferno'
require 'sidekiq-cron'

require_relative 'lib/inferno_platform_template/delete_old_sessions'
require_relative 'lib/inferno_platform_template/patches'
require_relative 'lib/inferno_platform_template/suite_input_defaults'
require_relative 'lib/inferno_platform_template/database_pool'

# Per-runnable duration tracking is dev-only (see config.ru). Test runs execute in this
# process, so this is where the measuring happens.
require_relative 'lib/inferno_platform_template/result_duration' if ENV['RESULT_DURATION_ENABLED'] == 'true'

# Configure OpenTelemetry for inferno-worker spans.
# Env vars set by the Helm chart:
#   OTEL_SERVICE_NAME              = inferno-worker
#   OTEL_EXPORTER_OTLP_ENDPOINT   = http://k8s-monitoring-alloy-metrics.monitoring.svc:4318
#   OTEL_EXPORTER_OTLP_PROTOCOL   = http/protobuf
if ENV['OTEL_EXPORTER_OTLP_ENDPOINT']
  require 'opentelemetry/sdk'
  require 'opentelemetry/exporter/otlp'
  require 'opentelemetry/instrumentation/faraday'
  require 'opentelemetry/instrumentation/net/http'
  require 'opentelemetry/instrumentation/sidekiq'

  OpenTelemetry::SDK.configure do |c|
    c.use 'OpenTelemetry::Instrumentation::Faraday'
    c.use 'OpenTelemetry::Instrumentation::Net::HTTP'
    c.use 'OpenTelemetry::Instrumentation::Sidekiq'
  end

  # Per-test spans. Required after SDK.configure so the tracer provider it installs is the
  # one the patch resolves, and only here because test runs execute in this process.
  require_relative 'lib/inferno_platform_template/test_tracing'
end

Inferno::Application.finalize!
InfernoPlatformTemplate::SuiteInputDefaults.apply!

InfernoPlatformTemplate::DatabasePool.configure!

InfernoPlatformTemplate::DeleteOldSessions.add_to_schedule
