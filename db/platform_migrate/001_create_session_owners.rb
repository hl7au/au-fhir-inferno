# Owner key digests for test sessions (hl7au/au-fhir-inferno#248,
# docs/session-access-control.md). One row per session created after the change; a
# session without a row is a "legacy" session. Only the SHA-256 digest of the key is
# stored, never the key.
#
# No foreign key to test_sessions: DeleteOldSessions keeps test_sessions rows (it purges
# their data), and a constraint here would only add a failure mode to session creation.
Sequel.migration do
  change do
    create_table?(:session_owners) do
      String :test_session_id, primary_key: true, size: 255
      String :key_digest, null: false, size: 64
      DateTime :created_at, null: false
    end
  end
end
