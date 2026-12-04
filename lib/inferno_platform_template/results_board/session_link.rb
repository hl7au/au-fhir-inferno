# Adds "Publish this result" to the footer link list Inferno Core renders for each AU
# suite, only while the board is enabled. The link carries no session: config/banner.html.erb
# adds #session= on click, in the fragment, which the browser never sends to a server, so the
# session ID stays out of request lines and logs and is never part of a configured URL.
module InfernoPlatformTemplate
  module ResultsBoard
    module SessionLink
      LINK = { label: 'Publish this result', url: '/board/publish/' }.freeze
      EVENT_LABEL = 'Submit to event: '.freeze

      # events: the configured events. A suite an event accepts also gets "Submit to event:
      # <name>" while that event has not ended or been archived at boot; the page itself
      # says when submissions are closed.
      def self.apply!(suites = Inferno::Repositories::TestSuites.new.all, enabled: ResultsBoard.enabled?,
                      events: enabled ? EventConfig.events.values : [], now: Time.now)
        suites.each do |suite|
          next if SuiteCatalog.kit_for(suite.id).nil?

          links = suite.links
          links.reject! { |link| link[:label] == LINK[:label] || link[:label].to_s.start_with?(EVENT_LABEL) }
          next unless enabled

          links << LINK.dup
          events.each do |event|
            next unless event.suites.include?(suite.id.to_s) && %w[upcoming practice live].include?(event.state(now))

            links << { label: "#{EVENT_LABEL}#{event.name}", url: "/board/event/submit/?id=#{event.id}" }
          end
        end
      end
    end
  end
end
