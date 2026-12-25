FROM ubuntu:26.04 AS base

RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ruby ruby-dev bundler build-essential libsqlite3-dev libyaml-dev ca-certificates \
 && rm -rf /var/lib/apt/lists/*

ENV LANG=C.UTF-8 LC_ALL=C.UTF-8
WORKDIR /app
COPY Gemfile ./
COPY ci/patch-data-objects.sh ci/
RUN bundle install && ci/patch-data-objects.sh

FROM base AS vhci
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      qemu-system-x86 rfkill curl xz-utils libglib2.0-dev libdbus-1-dev libreadline-dev libical-dev \
 && rm -rf /var/lib/apt/lists/*
COPY ci/vhci/bluez.version ci/vhci/bluez.sha256 ci/vhci/build-bluez-tools.sh /bluez-build/
RUN cd /bluez-build \
 && curl -fsSL -o "bluez-$(cat bluez.version).tar.xz" "https://www.kernel.org/pub/linux/bluetooth/bluez-$(cat bluez.version).tar.xz" \
 && sha256sum -c bluez.sha256 \
 && nice -n 19 ./build-bluez-tools.sh "bluez-$(cat bluez.version).tar.xz" /opt/bluez \
 && ln -s /opt/bluez/monitor/btmon /opt/bluez/tools/hcitool /usr/local/bin/ \
 && rm -rf /bluez-build
COPY . .
CMD ["ci/vhci/run.sh"]

FROM base AS unit
COPY . .
RUN printf '#!/bin/sh\nexit 0\n' > /usr/local/bin/btmon && chmod +x /usr/local/bin/btmon
CMD ["ci/run-specs.sh"]
