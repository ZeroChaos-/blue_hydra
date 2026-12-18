FROM alpine:3.23

RUN apk add --no-cache ruby ruby-dev ruby-bundler build-base sqlite-dev yaml-dev \
      ruby-bigdecimal tzdata

ENV LANG=C.UTF-8 LC_ALL=C.UTF-8
WORKDIR /app
COPY Gemfile ./
COPY ci/patch-data-objects.sh ci/
RUN bundle install && ci/patch-data-objects.sh
COPY . .
RUN printf '#!/bin/sh\nexit 0\n' > /usr/local/bin/btmon && chmod +x /usr/local/bin/btmon
CMD ["ci/run-specs.sh"]
