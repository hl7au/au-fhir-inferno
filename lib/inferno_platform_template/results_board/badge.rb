# A flat two-part SVG badge: "tested with" on the left, then the IG, kit version and run
# month. Deliberately neutral blue, never green: it records that a test run happened and
# was published, not that anything passed. Expired, withdrawn and unknown entries render
# grey with that word, so a badge copied elsewhere cannot outlive its entry.
#
# The badge links nowhere itself (an <a> inside an SVG served as an image does nothing);
# the publish page gives the publisher HTML and Markdown in which the image links to the
# entry page. Every piece of text is XML-escaped.
require 'cgi'

module InfernoPlatformTemplate
  module ResultsBoard
    module Badge
      LIVE_COLOUR = '#2f6bac'.freeze
      INACTIVE_COLOUR = '#6c757d'.freeze
      LABEL_COLOUR = '#555'.freeze
      LABEL = 'tested with'.freeze
      SEPARATOR = " · ".freeze

      module_function

      # row: an entry row (or nil for an unknown ID).
      def render(row, now = Time.now)
        state = row.nil? ? 'unknown' : Presenter.state(row, now)
        svg(LABEL, message(row, state), state == 'live' ? LIVE_COLOUR : INACTIVE_COLOUR)
      end

      def message(row, state)
        return 'unknown entry' if row.nil?
        return 'withdrawn' if state == 'withdrawn'
        return 'superseded' if state == 'superseded'

        parts = ["#{row[:ig_short_name]} #{row[:ig_version]}", row[:kit_version].to_s,
                 row[:run_finished_at].utc.strftime('%b %Y')]
        parts << 'partial' if row[:scope] == 'partial'
        parts << 'expired' if state == 'expired'
        parts.reject(&:empty?).join(SEPARATOR)
      end

      # Widths approximate Verdana 11px (the usual flat badge face) at about 6.5px a
      # character, which is close enough for these short strings.
      def svg(label, message, colour)
        left = text_width(label)
        right = text_width(message)
        total = left + right
        label_text = CGI.escapeHTML(label)
        message_text = CGI.escapeHTML(message)
        <<~SVG
          <svg xmlns="http://www.w3.org/2000/svg" width="#{total}" height="20" role="img" aria-label="#{label_text}: #{message_text}">
          <title>#{label_text}: #{message_text}</title>
          <linearGradient id="s" x2="0" y2="100%"><stop offset="0" stop-color="#bbb" stop-opacity=".1"/><stop offset="1" stop-opacity=".1"/></linearGradient>
          <clipPath id="r"><rect width="#{total}" height="20" rx="3" fill="#fff"/></clipPath>
          <g clip-path="url(#r)"><rect width="#{left}" height="20" fill="#{LABEL_COLOUR}"/><rect x="#{left}" width="#{right}" height="20" fill="#{colour}"/><rect width="#{total}" height="20" fill="url(#s)"/></g>
          <g fill="#fff" text-anchor="middle" font-family="Verdana,Geneva,DejaVu Sans,sans-serif" font-size="11">
          <text x="#{left / 2.0}" y="15" fill="#010101" fill-opacity=".3">#{label_text}</text><text x="#{left / 2.0}" y="14">#{label_text}</text>
          <text x="#{left + (right / 2.0)}" y="15" fill="#010101" fill-opacity=".3">#{message_text}</text><text x="#{left + (right / 2.0)}" y="14">#{message_text}</text>
          </g>
          </svg>
        SVG
      end

      def text_width(text)
        (text.to_s.length * 6.5).ceil + 12
      end
    end
  end
end
