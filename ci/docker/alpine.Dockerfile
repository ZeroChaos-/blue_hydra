FROM alpine:3.23 AS base

RUN apk add --no-cache ruby ruby-dev ruby-bundler build-base sqlite-dev yaml-dev \
      ruby-bigdecimal tzdata

ENV LANG=C.UTF-8 LC_ALL=C.UTF-8
WORKDIR /app
COPY Gemfile ./
COPY ci/patch-data-objects.sh ci/
RUN bundle install && ci/patch-data-objects.sh

FROM base AS vhci
RUN apk add --no-cache qemu-system-x86_64 curl xz linux-headers glib-dev dbus-dev \
      readline-dev libical-dev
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
