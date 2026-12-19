# Builds the VM kernel; the final stage holds only bzImage.
# Build context is ci/vm-kernel; use ci/vm-kernel/build-docker.sh.
FROM ubuntu:26.04 AS build
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      build-essential bc bison flex perl libelf-dev libssl-dev xz-utils curl ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /kernel
COPY version sha256 ./
RUN v=$(cat version) \
 && curl -fsSL -o "linux-$v.tar.xz" "https://cdn.kernel.org/pub/linux/kernel/v${v%%.*}.x/linux-$v.tar.xz" \
 && sha256sum -c sha256
COPY config build.sh ./
RUN nice -n 19 ./build.sh "linux-$(cat version).tar.xz" /kernel/out

FROM scratch
COPY --from=build /kernel/out/bzImage /bzImage
