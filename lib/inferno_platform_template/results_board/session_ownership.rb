# INTERIM. To be replaced by the session ownership contract from
# hl7au/au-fhir-inferno#248 (session authentication), which another change owns.
#
# This is the one seam that decides whether the caller may publish a session. Every
# publish path (preview and publish) calls owner? and nothing else decides ownership, so
# adopting the #248 contract changes this file only.
#
# Today Inferno has no notion of a session owner: possession of the session ID is the only
# credential there is, and the same possession already lets the holder read the session's
# inputs and requests through Inferno's API. So the interim answer is "the session exists".
# That is no weaker than Inferno itself today, and it is exactly what #248 must tighten.
module InfernoPlatformTemplate
  module ResultsBoard
    module SessionOwnership
      module_function

      # request: the Rack::Request making the publish call (the #248 contract will read its
      # credentials). session_id: the session the caller wants to publish.
      def owner?(_request, session_id)
        return false unless session_id.is_a?(String) && !session_id.empty?

        !Inferno::Repositories::TestSessions::Model.where(id: session_id).get(:id).nil?
      end
    end
  end
end
