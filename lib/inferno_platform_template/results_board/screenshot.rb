# Exchange report screenshots: base64 PNG or JPEG, typed by magic bytes (never by what the
# client says), capped in size, stored as bytes and served back with the detected type,
# nosniff, a fixed inline filename and a Content-Security-Policy that allows nothing, so a
# file that is not really an image cannot run as anything else.
require 'base64'

module InfernoPlatformTemplate
  module ResultsBoard
    module Screenshot
      class Invalid < StandardError; end

      MAX_BYTES = 1_500_000
      # Base64 of MAX_BYTES, plus room for a data: URL prefix.
      MAX_ENCODED = ((MAX_BYTES + 2) / 3 * 4) + 64
      MAX_DIMENSION = 10_000
      PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b.freeze
      JPEG_SIGNATURE = "\xFF\xD8\xFF".b.freeze
      TYPES = { 'image/png' => 'png', 'image/jpeg' => 'jpg' }.freeze
      DATA_URL = %r{\Adata:image/(?:png|jpeg);base64,}

      module_function

      # [bytes, content_type] from a base64 string (optionally a data: URL). Raises Invalid.
      def decode!(value)
        raise Invalid, 'The screenshot must be a base64 PNG or JPEG image.' unless value.is_a?(String)
        raise Invalid, "The screenshot is larger than #{MAX_BYTES / 1000} KB." if value.bytesize > MAX_ENCODED

        bytes = Base64.strict_decode64(value.sub(DATA_URL, '').delete("\r\n"))
        raise Invalid, "The screenshot is larger than #{MAX_BYTES / 1000} KB." if bytes.bytesize > MAX_BYTES

        [bytes, content_type!(bytes)]
      rescue ArgumentError
        raise Invalid, 'The screenshot must be a base64 PNG or JPEG image.'
      end

      def content_type!(bytes)
        bytes = bytes.b
        if bytes.start_with?(PNG_SIGNATURE) && bytes.byteslice(12, 4) == 'IHDR'
          width, height = bytes.byteslice(16, 8).unpack('NN')
          raise Invalid, 'The screenshot dimensions are not usable.' unless dimensions_ok?(width, height)

          return 'image/png'
        end
        return 'image/jpeg' if bytes.start_with?(JPEG_SIGNATURE) && bytes.bytesize > 100

        raise Invalid, 'The screenshot must be a PNG or JPEG image.'
      end

      def dimensions_ok?(width, height)
        width.to_i.between?(1, MAX_DIMENSION) && height.to_i.between?(1, MAX_DIMENSION)
      end

      def filename(content_type)
        "report-screenshot.#{TYPES.fetch(content_type)}"
      end

      def headers(content_type)
        {
          'Content-Type' => content_type,
          'X-Content-Type-Options' => 'nosniff',
          'Content-Disposition' => %(inline; filename="#{filename(content_type)}"),
          'Content-Security-Policy' => "default-src 'none'",
          'Cache-Control' => 'no-store'
        }
      end
    end
  end
end
