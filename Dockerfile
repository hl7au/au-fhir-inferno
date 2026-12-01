# Two stages on the same slim Ruby base. The build stage carries the compiler toolchain,
# headers and git that `bundle install` needs; the runtime stage gets only the installed
# bundle and the app. The previous single-stage image was built on the full ruby image
# (buildpack-deps: compilers, linux-libc-dev, ImageMagick and dozens of other -dev
# packages), none of which the app uses at runtime, and they made up nearly all of its
# vulnerability findings.
#
# Ruby is the latest 3.3 patch release on the current Debian slim base (trixie).
# inferno_suite_generator's gemspec allows any Ruby from 3.3.6 up to, not including, 3.4;
# moving to 3.4 is a separate decision. Keep RUBY_VERSION in step with .ruby-version, the
# ruby directive in Gemfile.common, the RUBY VERSION stanza in Gemfile.lock,
# Gemfile.dev.lock and Gemfile.ci-build.lock, and ruby-version in the
# build-and-release-package, ci-build-environment and quality-control workflows.
ARG RUBY_VERSION=3.3.14
# The slim images no longer ship any -dev packages (no libc6-dev or linux-libc-dev), so
# the base stage needs no purge. The tag is pinned by version, not digest, so every build
# picks up the upstream rebuild of its Debian base.
FROM ruby:${RUBY_VERSION}-slim-trixie AS base

# Upstream rebuilds the tag only when its Debian base image is refreshed, and Debian
# security updates land in between: ruby:3.3.14-slim-trixie had three pending
# (libzstd1, login.defs, passwd) four days after it was built. Applying them here, in the
# stage both the build and runtime stages start from, keeps each image as current as the
# day it was built. Only already-installed packages are upgraded; nothing new is added.
RUN apt-get update -qq && \
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends && \
    rm -rf /var/lib/apt/lists/*

ENV INSTALL_PATH=/opt/inferno/
ENV APP_ENV=production
RUN mkdir -p $INSTALL_PATH

WORKDIR $INSTALL_PATH

# Select the dependency set: the default Gemfile (released test kits, what master
# builds once for staging + prod), Gemfile.dev (bleeding-edge, unreleased test-kit
# commits) for preview environments, or Gemfile.ci-build (each kit's ci-build branch) for
# the ci-build environment. Each Gemfile has its own lockfile (Gemfile.lock,
# Gemfile.dev.lock, Gemfile.ci-build.lock); the ci-build workflow relocks the last one's
# two kits before it builds.
ARG BUNDLE_GEMFILE=Gemfile
ENV BUNDLE_GEMFILE=$INSTALL_PATH$BUNDLE_GEMFILE


FROM base AS build

# build-essential compiles the gems that ship no precompiled x86_64-linux build
# (bigdecimal, json, nio4r, oj, puma, racc). The -dev packages supply the headers those
# native extensions build against, installed in this stage only so the runtime image
# stays free of them; libssl-dev also keeps puma's SSL support compiled in, as it was on
# the full image. git fetches the git-sourced gems in Gemfile.common
# (validation_test_kit, inferno_suite_generator).
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential git \
      libffi-dev libgmp-dev libssl-dev libyaml-dev zlib1g-dev && \
    rm -rf /var/lib/apt/lists/*

# Gemfile* also matches Gemfile.common, Gemfile.dev and the *.lock files.
COPY Gemfile* $INSTALL_PATH
# The base image's bundler is the one the lockfiles are BUNDLED WITH; if a lockfile names a
# different version, bundler installs that version into the bundle and switches to it.
# Frozen mode: build strictly from the committed lockfile so the image is reproducible
# and the build fails fast if the lockfile is out of sync with the Gemfile.
# The downloaded .gem files, the bare git caches and the checkouts' .git directories are
# only needed to install, not to load, so they are dropped before the runtime copy.
RUN bundle config set --local frozen 'true' && \
    bundle install && \
    rm -rf /usr/local/bundle/cache /usr/local/bundle/bundler/gems/*/.git


FROM base

# GEM_HOME and BUNDLE_APP_CONFIG are both /usr/local/bundle in the ruby image, so this
# carries the installed gems, the git-sourced gem checkouts and the frozen setting.
COPY --from=build /usr/local/bundle /usr/local/bundle

ADD . $INSTALL_PATH

# The generated Jekyll landing site, served by lib/inferno_platform_template/static_site.rb
# (the app serves it itself; there is no separate web server image). _site is gitignored and built by
# `rake web:generate_{dev,prod}` before docker build (see build-and-release-package.yaml),
# so it is not part of the source tree the ADD above copies from a clean checkout. Copied
# explicitly rather than relied on so a build with no generated site fails here, loudly,
# rather than producing an image that serves no landing page.
COPY ./_site $INSTALL_PATH/_site

EXPOSE 4567
CMD ["bundle", "exec", "puma"]
