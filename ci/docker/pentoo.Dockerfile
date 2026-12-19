FROM pentoolinux/pentoo-core AS base

# The image ships no Ruby and no portage tree; the Pentoo profile is a binary
# one, so ruby and bundler come from the Gentoo binhost. virtual/rubygems is an
# empty virtual with no binary, hence --getbinpkg rather than --getbinpkgonly.
RUN emerge-webrsync -q && emerge --sync pentoo \
 && emerge -q --getbinpkg --noreplace dev-lang/ruby:3.3 dev-ruby/bundler \
 && eselect ruby set ruby33 \
 && rm -rf /var/db/repos/* /var/cache/distfiles/* /var/tmp/portage/*

ENV LANG=C.UTF-8 LC_ALL=C.UTF-8
WORKDIR /app
COPY Gemfile ./
COPY ci/patch-data-objects.sh ci/
RUN bundle install && ci/patch-data-objects.sh

FROM base AS unit
COPY . .
RUN printf '#!/bin/sh\nexit 0\n' > /usr/local/bin/btmon && chmod +x /usr/local/bin/btmon
CMD ["ci/run-specs.sh"]
