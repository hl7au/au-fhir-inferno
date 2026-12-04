# Adds "Publish this result" to the footer link list Inferno Core renders for each AU
# suite, only while the board is enabled. The link carries no session: config/banner.html.erb
# adds ?session= on click, the way it does for the feedback link, so the session ID stays
# on this origin and is never part of a configured URL.
module InfernoPlatformTemplate
  module ResultsBoard
    module SessionLink
      LINK = { label: 'Publish this result', url: '/board/publish/' }.freeze

      def self.apply!(suites = Inferno::Repositories::TestSuites.new.all, enabled: ResultsBoard.enabled?)
        suites.each do |suite|
          next if SuiteCatalog.kit_for(suite.id).nil?

          links = suite.links
          links.reject! { |link| link[:label] == LINK[:label] }
          links << LINK.dup if enabled
        end
      end
    end
  end
end
