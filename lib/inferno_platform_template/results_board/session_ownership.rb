# The one seam that decides whether the caller may publish a session. Every publish path
# (preview and publish) calls owner? and nothing else decides ownership.
#
# The contract is InfernoPlatformTemplate::SessionAccess from hl7au/au-fhir-inferno#248
# (docs/session-access-control.md once that change merges): the browser or API client
# that created a session holds a random owner key, in the inferno_session_keys cookie or
# the X-Inferno-Session-Key header, and the server stores only its digest. Its levels are
# :owner, :viewer (the session has an owner and the request did not prove it, which is
# all a share link gives) and :legacy (the session predates the change and has no owner
# record). Only :owner may publish. A legacy session cannot be published: nobody can
# prove they created it, so the vendor runs a new session.
#
# INTERIM. Until #248 is merged SessionAccess is not defined in this image, and Inferno
# has no notion of a session owner: possession of the session ID is the only credential
# there is, and it already lets the holder read the session's inputs and requests through
# Inferno's API. The fallback is therefore "the session exists", which is no weaker than
# Inferno itself today and adds no protection. Remove the fallback when #248 lands, so a
# build without the contract refuses to publish instead of falling back.
module InfernoPlatformTemplate
  module ResultsBoard
    module SessionOwnership
      module_function

      # request: the Rack::Request making the publish call. session_id: the session the
      # caller wants to publish.
      def owner?(request, session_id)
        return false unless session_id.is_a?(String) && !session_id.empty?
        return false unless session_exists?(session_id)
        return InfernoPlatformTemplate::SessionAccess.owner?(request, session_id) if contract_available?

        true
      end

      def contract_available?
        InfernoPlatformTemplate.const_defined?(:SessionAccess)
      end

      def session_exists?(session_id)
        !Inferno::Repositories::TestSessions::Model.where(id: session_id).get(:id).nil?
      end
    end
  end
end
