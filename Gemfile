# frozen_string_literal: true

# PRODUCTION / released dependency set. This is the DEFAULT Gemfile (the one bundler
# uses unless BUNDLE_GEMFILE says otherwise) and the set that ships to prod
# (inferno.hl7.org.au). It pins the test kits to RELEASED gem versions, or to a stable
# commit where no release exists yet.
#
# For the dev environment and local work against bleeding-edge, unreleased test-kit
# commits, use Gemfile.dev (which has its own Gemfile.dev.lock):
#
#   BUNDLE_GEMFILE=Gemfile.dev bundle install
#
# Keeping the unreleased test-kit SHAs in Gemfile.dev means this file and Gemfile.lock
# stay identical on the development and master branches, so development -> master
# merges never conflict on, or silently leak unreleased versions into, prod.

eval_gemfile 'Gemfile.common'

# Released AU Core test kit (published on RubyGems by hl7au). '~> 1.5.0' means
# >= 1.5.0, < 1.6.0; Gemfile.lock pins the exact version. 1.5.0 adds the AU Core
# 3.0.0-preview1 suite (au_core_v300_preview1) and removes the v2.1.0-draft and
# v3.0.0-ballot1 suites, so sessions saved on those two no longer load. Its preview1 suite
# needs inferno_suite_generator c6d1a90 or later (Gemfile.common).
gem 'au_core_test_kit', '~> 1.5.0'

# Released AU PS test kit (published on RubyGems by hl7au). '~> 1.1.0' means
# >= 1.1.0, < 1.2.0; Gemfile.lock pins the exact version. 1.1.0 adds the AU PS
# 1.1.0-draft suite (au_ps_v110_draft) alongside au_ps_v100 and allows inferno_core 1.6.
gem 'au_ps_inferno', '~> 1.1.0'
