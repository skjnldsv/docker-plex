ARG OUTPUT=/output
FROM alpine:edge AS builder
RUN apk add --no-cache \
    autoconf \
    automake \
    binutils \
    cmake \
    curl \
    dpkg \
    file \
    g++ \
    gcc \
    git \
    libc6-compat \
    libdrm-dev \
    libtool \
    libxshmfence \
    linux-headers \
    make \
    mesa-va-gallium \
    musl-dev \
    nghttp2-dev \
    pkgconfig \
    xxd

# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
FROM builder AS amd

ARG CFLAGS
ARG LDFLAGS
ARG MAKEFLAGS
ARG OUTPUT
ARG DESTDIR

WORKDIR /tmp/amd

RUN ls -la /usr/lib/
RUN ls -la /usr/lib/dri/

RUN apk add  xf86-video-amdgpu linux-firmware-amdgpu --no-cache --update-cache \
 && apk add --no-cache -X http://dl-cdn.alpinelinux.org/alpine/edge/testing libva-utils \
 && mkdir -p "$OUTPUT/usr/bin" \
 && cp -a /usr/bin/vainfo "$OUTPUT/usr/bin" \
 && mkdir -p "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libbsd*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libdrm*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libelf*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libexpat*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libffi*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libgallium*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libgcc_s*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libLLVM*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libmd*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libstdc++*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libva*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libwayland*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libX*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libxcb*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libxml2*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libxshmfence*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libz*.so* "$OUTPUT/usr/lib" \
 && cp -a /usr/lib/libzstd*.so* "$OUTPUT/usr/lib" \
 && mkdir -p "$OUTPUT/usr/lib/dri" \
 && cp -a /usr/lib/dri/*.so* "$OUTPUT/usr/lib/dri" \
 && mkdir -p "$OUTPUT/usr/share/libdrm" \
 && cp -a /lib/ld-musl-x86_64.so.1 "$OUTPUT/usr/lib" \
 && cp -a /usr/share/libdrm/* "$OUTPUT/usr/share/libdrm"

# Collect every library the VA driver links against. A fixed list misses new
# Mesa dependencies such as libSPIRV-Tools.so, and the driver then fails to load.
RUN mkdir -p "$OUTPUT/driver-deps" \
 && ldd /usr/lib/dri/radeonsi_drv_video.so \
  | awk '$3 ~ "^/usr/lib/" { print $3 }' | sort -u > /tmp/driver-deps \
 && grep -q libdrm_amdgpu /tmp/driver-deps \
 && xargs -I{} cp -L {} "$OUTPUT/driver-deps/" < /tmp/driver-deps

# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
from ghcr.io/linuxserver/plex:latest
ARG OUTPUT

# Install AMD drivers
RUN apt-get update \
 && apt-get install -y software-properties-common

RUN add-apt-repository ppa:oibaf/graphics-drivers -y

# ROCm OpenCL comes from the Ubuntu archive (rocm-opencl-icd): repo.radeon.com
# only publishes jammy/noble dists, so it cannot be used on newer releases.
# libavutil is resolved by name since the soname suffix changes every release.
RUN apt-get update \
 && apt-get install -y \
	vainfo \
	mesa-va-drivers \
	mesa-vdpau-drivers \
	libdrm-amdgpu1 \
	rocm-opencl-icd \
	"$(apt-cache search --names-only '^libavutil[0-9]+$' | cut -d' ' -f1 | sort -V | tail -1)" \
 && apt-get clean

# Copy lib files
COPY --from=amd $OUTPUT/usr/lib/dri/*.so* /usr/lib/plexmediaserver/lib/dri/
COPY --from=amd $OUTPUT/usr/lib/ld-musl-x86_64.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libdrm*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libelf*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libffi*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libgcc_s*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libgallium*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libLLVM*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libstdc++*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libva*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libxml2*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libz*.so.* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/usr/lib/libzstd*.so* /usr/lib/plexmediaserver/lib/
COPY --from=amd $OUTPUT/driver-deps/ /tmp/driver-deps/

# Add the libraries that are still missing. Never replace a library that Plex
# ships. Then fail the build if the driver or Plex itself could not load.
RUN set -e; cd /usr/lib/plexmediaserver/lib; \
 for lib in /tmp/driver-deps/*; do \
  [ -e "${lib##*/}" ] || cp "$lib" .; \
 done; \
 rm -r /tmp/driver-deps; \
 for file in dri/radeonsi_drv_video.so "../Plex Media Server" "../Plex Media Scanner" "../Plex Transcoder"; do \
  ./ld-musl-x86_64.so.1 --library-path "$PWD" --list "$file" > /tmp/load.log 2>&1 || true; \
  if ! grep -q "=>" /tmp/load.log || grep -E "Error|not found" /tmp/load.log; then \
   echo "$file does not load"; exit 1; \
  fi; \
 done; \
 rm /tmp/load.log

# Plex downloads its own, older AMD driver and prefers it. The wrapper selects
# the driver of this image for VAAPI transcodes on AMD, and lets the GPU convert HDR
# films. plex-amd-check.sh runs before Plex and checks the colors on the real card.
# The tests check both with a fake transcoder and fail the build if a choice is wrong.
COPY plex-transcoder-wrapper.sh plex-amd-check.sh hdr-curves.txt tests/ /tmp/plex-amd/
COPY s6/init-plex-amd/ /etc/s6-overlay/s6-rc.d/init-plex-amd/
RUN cd /tmp/plex-amd \
 && sh wrapper-test.sh plex-transcoder-wrapper.sh \
 && bash check-test.sh plex-amd-check.sh hdr-curves.txt \
 && install -m 755 -D plex-amd-check.sh /etc/s6-overlay/s6-rc.d/init-plex-amd/run \
 && install -m 644 -D hdr-curves.txt /usr/share/plex-amd/hdr-curves.txt \
 && cd /etc/s6-overlay/s6-rc.d \
 && mkdir -p init-plex-amd/dependencies.d \
 && touch init-plex-amd/dependencies.d/init-plex-update \
  init-config-end/dependencies.d/init-plex-amd user/contents.d/init-plex-amd \
 && cd /usr/lib/plexmediaserver \
 && mv "Plex Transcoder" "Plex Transcoder.orig" \
 && install -m 755 /tmp/plex-amd/plex-transcoder-wrapper.sh "Plex Transcoder" \
 && rm -r /tmp/plex-amd

# Optional WireGuard VPN support
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
    wireguard-tools \
    iproute2 \
    iptables \
 && rm -rf /var/lib/apt/lists/*

COPY --chmod=755 vpn-init.sh /usr/local/bin/vpn-init

ENTRYPOINT ["/usr/local/bin/vpn-init"]
