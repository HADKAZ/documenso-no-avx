# documenso-no-avx

A patched [Documenso](https://github.com/documenso/documenso) Docker image that runs on x86-64 CPUs **without AVX/AVX2**, including old Xeons and virtual CPUs such as Proxmox `kvm64` or QEMU `qemu64`.

The official image crashes on these CPUs with `Illegal instruction` (SIGILL, exit code 132) during startup.

## What actually needs AVX

Each native module in `documenso/documenso:v2.23.1` was tested under QEMU CPU emulation:

| Module | Requires | Effect on a CPU without AVX | Fix |
|---|---|---|---|
| `@napi-rs/canvas` 0.1.83 (and every release up to 1.2.1) | **x86-64-v3** (AVX2/FMA/BMI2) | SIGILL when the module loads. `pdfjs-dist` loads it on import, so the server dies at boot | Replaced by a shim over `@documenso/skia-canvas`, which is already in the image and already used by Documenso for PDF rendering |
| `sharp` 0.35.5 + prebuilt `@img/sharp-libvips` | **x86-64-v2** (SSE4.2/POPCNT) | Works on SSE4.2 CPUs without AVX, but crashes on `kvm64`/`qemu64` | Rebuilt from source against libvips 8.18.7 compiled with `-march=x86-64` |
| `@documenso/skia-canvas`, Prisma, `@node-rs/argon2`/`bcrypt`, `msgpackr-extract`, Node 24 | baseline | OK | none |

So sharp/libvips is only part of the story. On a CPU that has SSE4.2 but no AVX, the crash comes from `@napi-rs/canvas`.

## Build

```sh
docker build -t documenso-noavx:v2.23.1 .
# push it to your registry, then use it in place of documenso/documenso in your k8s manifests / Helm values
docker tag documenso-noavx:v2.23.1 registry.example.com/documenso-noavx:v2.23.1
docker push registry.example.com/documenso-noavx:v2.23.1
```

Build args:

| Arg | Default | Notes |
|---|---|---|
| `DOCUMENSO_IMAGE` | `documenso/documenso:v2.23.1` | Upstream image to patch. Docker Hub tags use the `v` prefix |
| `BUILDER_IMAGE` | `node:24-alpine3.23` | Must match the upstream image's Alpine release and Node major |
| `VIPS_VERSION` / `VIPS_SHA256` | `8.18.7` / pinned | Must satisfy `config.libvips` in the bundled sharp's `package.json` |
| `TARGET_MARCH` | `x86-64` | Use `x86-64-v2` if every node has SSE4.2 |

The image runs unchanged otherwise: same entrypoint, `nodejs` user, `start.sh` and environment variables.

## Verify (on any machine)

```sh
./test/verify.sh documenso-noavx:v2.23.1            # emulates qemu64 (v1) and Westmere (v2, no AVX)
./test/verify.sh documenso/documenso:v2.23.1         # control: upstream crashes with SIGILL
```

The script downloads a static `qemu-x86_64` into `test/.qemu/` and runs the image's Node under emulated CPUs. It checks sharp (resize, jpeg/png/webp/gif/tiff, SVG via librsvg), the canvas shim (the AI detect-fields code path), pdfjs page rendering, and that the server boots and answers HTTP. The health endpoint returns 500 here because no database is attached. That is expected.

You can also check a node directly with `grep -o -w 'avx2\|avx\|sse4_2' /proc/cpuinfo | sort -u`.

## Upgrading Documenso

Change `DOCUMENSO_IMAGE` and rebuild. The build fails if a check breaks: sharp must load, the shim must be active, and no `@img`/`@napi-rs/canvas` native binary may remain. After an upgrade, check these:

- Did the sharp version change? Then set `VIPS_VERSION` to its `config.libvips` minimum and update the checksum.
- Did the Alpine or Node major change? Then update `BUILDER_IMAGE`.
- Does new Documenso code use more `@napi-rs/canvas` API? Run `grep -rn "napi-rs/canvas" /app/apps/remix/build/server` inside the image. The shim supports `createCanvas`, `Canvas`, `loadImage`, `Image`, `ImageData`, `Path2D`, `DOM*`, `encode`/`encodeSync`/`toBuffer(mime)`/`toDataURL`, and part of `GlobalFonts`. Anything else needs adding to `shim/napi-rs-canvas/index.js`.

Then run `./test/verify.sh` again.

## Limitations

- The libvips build covers JPEG, PNG, WebP, GIF, TIFF, SVG, HEIF/AVIF (through Alpine's libheif), ICC, EXIF and text. JPEG-XL, PDF input (poppler), OpenEXR and similar formats are not included. Documenso does not use them.
- libvips uses Alpine's libjpeg-turbo rather than the prebuilt mozjpeg, so JPEG files may differ slightly in size.
- The shim covers what Documenso and pdfjs use. It is not a full replacement for `@napi-rs/canvas`.
