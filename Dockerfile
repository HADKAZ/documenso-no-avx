# syntax=docker/dockerfile:1
#
# Documenso without AVX / AVX2 requirements.
#
# Patches the official image instead of rebuilding Documenso:
#   1. sharp   -> rebuilt from source against a libvips compiled for baseline x86-64
#                 (the prebuilt @img/sharp-libvips-* binaries need x86-64-v2: SSE4.2/POPCNT,
#                 and crash with SIGILL on e.g. Proxmox "kvm64" / QEMU "qemu64" vCPUs).
#   2. @napi-rs/canvas -> replaced by a shim over @documenso/skia-canvas
#                 (every published @napi-rs/canvas linux-x64 build needs x86-64-v3: AVX2/FMA/BMI2,
#                 and pdfjs-dist loads it eagerly, so the server dies on the first PDF render).
#
# Build:   docker build -t documenso-noavx:2.23.1 .
# Verify:  ./test/verify.sh documenso-noavx:2.23.1

# Must be an Alpine 3.23 / Node 24 based Documenso image (see README for other versions).
ARG DOCUMENSO_IMAGE=documenso/documenso:v2.23.1
# Must match the Alpine release and Node major of DOCUMENSO_IMAGE (musl ABI + N-API headers).
ARG BUILDER_IMAGE=node:24-alpine3.23

FROM ${DOCUMENSO_IMAGE} AS documenso

# ---------------------------------------------------------------------------
# Stage 1: libvips + sharp for baseline x86-64
# ---------------------------------------------------------------------------
FROM ${BUILDER_IMAGE} AS vips-build

# Must satisfy sharp's package.json "config.libvips" (>=8.18.7 for sharp 0.35.x).
ARG VIPS_VERSION=8.18.7
ARG VIPS_SHA256=5baaead3b0bb20ffdb9e9ff09aa9fda08620923df77b63b436654cb5e0b3bf94
# x86-64 = baseline (SSE2 only). Use x86-64-v2 if your CPU has SSE4.2/POPCNT but no AVX.
ARG TARGET_MARCH=x86-64

ENV CFLAGS="-O2 -march=${TARGET_MARCH} -mtune=generic" \
    CXXFLAGS="-O2 -march=${TARGET_MARCH} -mtune=generic"

# Codec libraries come from Alpine, which builds x86_64 packages for baseline x86-64
# (anything SIMD in them, e.g. libjpeg-turbo, libwebp, highway, uses runtime CPU dispatch).
RUN apk add --no-cache \
      build-base meson ninja pkgconf python3 curl scanelf \
      glib-dev expat-dev zlib-dev \
      libjpeg-turbo-dev libpng-dev libwebp-dev tiff-dev cgif-dev \
      librsvg-dev pango-dev fontconfig-dev \
      lcms2-dev libexif-dev libheif-dev libimagequant-dev highway-dev

RUN curl -fsSLo /tmp/vips.tar.xz \
      "https://github.com/libvips/libvips/releases/download/v${VIPS_VERSION}/vips-${VIPS_VERSION}.tar.xz" \
 && echo "${VIPS_SHA256}  /tmp/vips.tar.xz" | sha256sum -c - \
 && mkdir /tmp/vips && tar -xJf /tmp/vips.tar.xz -C /tmp/vips --strip-components=1 \
 && cd /tmp/vips \
 && meson setup build \
      --prefix=/usr/local --libdir=lib --buildtype=plain \
      -Dmodules=disabled -Dintrospection=disabled -Dexamples=false \
      -Ddeprecated=false -Dcplusplus=true -Dhighway=enabled \
 && meson compile -C build \
 && meson install -C build \
 && rm -rf /tmp/vips /tmp/vips.tar.xz

# Rebuild the exact sharp copy shipped in the Documenso image (same version, same JS).
COPY --from=documenso /app/node_modules/sharp       /build/node_modules/sharp
COPY --from=documenso /app/node_modules/detect-libc /build/node_modules/detect-libc
COPY --from=documenso /app/node_modules/@img/colour /build/node_modules/@img/colour

RUN npm install -g --no-audit --no-fund node-gyp@12 node-addon-api@8
ENV NODE_PATH=/usr/local/lib/node_modules

RUN cd /build/node_modules/sharp \
 && rm -rf src/build \
 && SHARP_FORCE_GLOBAL_LIBVIPS=1 node install/build.js \
 && ls -l src/build/Release/sharp-linuxmusl-x64-*.node

# Collect the shared libraries libvips + sharp need at runtime, as Alpine "so:" provides,
# so the final stage installs exactly those (excluding libvips itself and Node-provided symbols).
RUN mkdir -p /out \
 && scanelf --needed --nobanner --format '%n#p' \
      /usr/local/lib/libvips.so.* /usr/local/lib/libvips-cpp.so.* \
      /build/node_modules/sharp/src/build/Release/sharp-*.node \
    | tr ',' '\n' | grep -v '^libvips' | sort -u | sed 's/^/so:/' > /out/so-deps \
 && cat /out/so-deps

# ---------------------------------------------------------------------------
# Stage 2: patched Documenso image
# ---------------------------------------------------------------------------
FROM ${DOCUMENSO_IMAGE}

USER root

COPY --from=vips-build /out/so-deps /tmp/so-deps
RUN apk add --no-cache $(cat /tmp/so-deps) && rm /tmp/so-deps

# libvips into /usr/local/lib (on musl's default library search path).
COPY --from=vips-build /usr/local/lib/libvips.so.42*     /usr/local/lib/
COPY --from=vips-build /usr/local/lib/libvips-cpp.so.42* /usr/local/lib/

# sharp tries src/build/Release/sharp-<platform>-<version>.node before any @img/* prebuilt.
# The prebuilts are removed anyway so a broken build fails loudly instead of SIGILL-ing later.
COPY --from=vips-build /build/node_modules/sharp/src/build/Release/sharp-linuxmusl-x64-*.node \
                       /app/node_modules/sharp/src/build/Release/
RUN rm -rf /app/node_modules/@img/sharp-linux-x64 \
           /app/node_modules/@img/sharp-linuxmusl-x64 \
           /app/node_modules/@img/sharp-libvips-linux-x64 \
           /app/node_modules/@img/sharp-libvips-linuxmusl-x64

# @napi-rs/canvas -> skia-canvas shim.
RUN rm -rf /app/node_modules/@napi-rs/canvas \
           /app/node_modules/@napi-rs/canvas-linux-x64-gnu \
           /app/node_modules/@napi-rs/canvas-linux-x64-musl
COPY shim/napi-rs-canvas/ /app/node_modules/@napi-rs/canvas/

# Fail the build if anything still resolves to the AVX binaries.
RUN cd /app/apps/remix \
 && node -e " \
      const sharp = require('sharp'); \
      if (!sharp.versions || !sharp.versions.vips) throw new Error('sharp not loaded'); \
      const c = require('@napi-rs/canvas'); \
      if (!c.__noAvxShim) throw new Error('@napi-rs/canvas shim not active'); \
      console.log('sharp', sharp.versions.sharp, 'libvips', sharp.versions.vips, '| @napi-rs/canvas shim OK');" \
 && ! find /app/node_modules/@img /app/node_modules/@napi-rs/canvas \( -name '*.node' -o -name '*.so*' \) | grep .

LABEL org.opencontainers.image.description="Documenso patched to run on x86-64 CPUs without AVX/AVX2 (sharp rebuilt for baseline x86-64, @napi-rs/canvas shimmed onto skia-canvas)"

USER nodejs
