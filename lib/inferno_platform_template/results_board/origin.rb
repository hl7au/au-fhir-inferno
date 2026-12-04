# The origin the board builds absolute URLs from, and the one a write's Origin header must
# match. Both are read without trusting X-Forwarded-Host, which any client can send: Rack's
# request.base_url honours it, so the board never uses base_url.
#
#   public  INFERNO_HOST when it is set (the canonical origin each environment configures,
#           as RequestHostRedirects and inferno_core use it), else the request's own origin
#   request the scheme the gateway saw (X-Forwarded-Proto, first value, else the socket's)
#           and the Host header (else SERVER_NAME and SERVER_PORT)
#
# A write is same-origin when its Origin is either of the two, so a deployment answering on
# a second hostname (prod serves two) still accepts writes from pages on that hostname.
require 'uri'

module InfernoPlatformTemplate
  module ResultsBoard
    module Origin
      HOST = /\A(?:[A-Za-z0-9.-]{1,253}|\[[0-9A-Fa-f:.]{2,45}\])(?::\d{1,5})?\z/

      module_function

      # scheme://host[:port] of a configured URL, or nil when unset or not an http(s) URL.
      def configured(value = ENV.fetch('INFERNO_HOST', nil))
        uri = URI.parse(value.to_s.strip)
        return nil unless uri.is_a?(URI::HTTP) && uri.host && !uri.host.empty?

        port = uri.port == uri.default_port ? '' : ":#{uri.port}"
        "#{uri.scheme}://#{uri.host}#{port}"
      rescue URI::InvalidURIError
        nil
      end

      def public_base(request, configured_origin)
        configured_origin || of_request(request)
      end

      def of_request(request)
        scheme = request.get_header('HTTP_X_FORWARDED_PROTO').to_s.split(',').first.to_s.strip.downcase
        scheme = request.get_header('rack.url_scheme').to_s unless %w[http https].include?(scheme)
        scheme = 'http' unless %w[http https].include?(scheme)
        "#{scheme}://#{host(request, scheme)}"
      end

      def host(request, scheme)
        header = request.get_header('HTTP_HOST').to_s
        return header if header.match?(HOST)

        name = request.get_header('SERVER_NAME').to_s
        port = request.get_header('SERVER_PORT').to_s
        default = (scheme == 'http' && port == '80') || (scheme == 'https' && port == '443') || port.empty?
        default ? name : "#{name}:#{port}"
      end

      def same_origin?(request, configured_origin)
        origin = request.get_header('HTTP_ORIGIN')
        return false if origin.nil?

        origin == of_request(request) || (!configured_origin.nil? && origin == configured_origin)
      end
    end
  end
end
