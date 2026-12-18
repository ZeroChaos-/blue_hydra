FROM ubuntu:26.04

RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ruby ruby-dev bundler build-essential libsqlite3-dev libyaml-dev ca-certificates \
 && rm -rf /var/lib/apt/lists/*

ENV LANG=C.UTF-8 LC_ALL=C.UTF-8
WORKDIR /app
COPY Gemfile ./
COPY ci/patch-data-objects.sh ci/
RUN bundle install && ci/patch-data-objects.sh
COPY . .
RUN printf '#!/bin/sh\nexit 0\n' > /usr/local/bin/btmon && chmod +x /usr/local/bin/btmon
CMD ["ci/run-specs.sh"]
