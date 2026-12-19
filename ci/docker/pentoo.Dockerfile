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

FROM base AS vhci
# Pentoo's binhost has no qemu, so it is built from source here: x86_64 softmmu
# only, minimal USE (6 min on 24 cores, about half an hour on a CI runner).
# Keep this the stage's first layer so the CI layer cache keeps it across
# changes below it. USE_EXPAND variables must come last on a package.use line.
RUN emerge-webrsync -q && emerge --sync pentoo \
 && mkdir -p /etc/portage/package.use \
 && echo 'app-emulation/qemu fdt seccomp -aio -alsa -bzip2 -curl -gtk -jpeg -lzo -ncurses -nfs -nls -numa -opengl -oss -pam -pipewire -png -pulseaudio -sdl -spice -usb -vnc -fuse -vde -virgl -usbredir -slirp -filecaps -gnutls -X -vte -sdl-image -systemtap -snappy -python QEMU_SOFTMMU_TARGETS: x86_64 QEMU_USER_TARGETS: -*' \
      > /etc/portage/package.use/qemu \
 && nice -n 19 emerge -q --usepkg --getbinpkg --autounmask=n --with-bdeps=n app-emulation/qemu \
 && rm -rf /var/db/repos/* /var/cache/distfiles/* /var/cache/binpkgs/* /var/tmp/portage/*
RUN emerge-webrsync -q && emerge --sync pentoo \
 && emerge -q --getbinpkg --noreplace net-misc/curl app-arch/xz-utils dev-libs/glib \
      sys-apps/dbus sys-libs/readline dev-libs/libical \
 && rm -rf /var/db/repos/* /var/cache/distfiles/* /var/cache/binpkgs/* /var/tmp/portage/*
# qemu serves the guest's root over 9p as the user running it, so the guest can
# exec only binaries that user can read, and Pentoo installs mount mode 4711.
RUN chmod o+r /bin/mount /bin/umount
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
