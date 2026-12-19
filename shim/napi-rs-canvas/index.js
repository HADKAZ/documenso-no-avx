'use strict';

/*
 * @napi-rs/canvas -> @documenso/skia-canvas compatibility shim.
 *
 * Why: every published @napi-rs/canvas linux-x64 binary (checked 0.1.83 .. 1.2.1)
 * is compiled for x86-64-v3 (Haswell: AVX2/FMA/BMI2) and dies with SIGILL on
 * load on older or virtualised CPUs. pdfjs-dist require()s it on module
 * evaluation, so a single SSR of the PDF viewer kills the whole Node process.
 *
 * @documenso/skia-canvas is already shipped in the image, already used by
 * Documenso for pdfjs rendering, and runs on baseline x86-64.
 *
 * Covered API surface (what Documenso 2.x + pdfjs-dist 5.x actually use):
 *   createCanvas, Canvas, loadImage, Image, ImageData, Path2D,
 *   DOMMatrix, DOMPoint, DOMRect, GlobalFonts (partial)
 *   canvas.encode(fmt, quality) / encodeSync / toBuffer(mime) / toDataURL(mime)
 */

const skia = require('@documenso/skia-canvas');

const FORMAT_BY_NAME = {
  png: 'png',
  jpeg: 'jpg',
  jpg: 'jpg',
  webp: 'webp',
  'image/png': 'png',
  'image/jpeg': 'jpg',
  'image/jpg': 'jpg',
  'image/webp': 'webp',
  raw: 'raw',
};

const toSkiaFormat = (fmt) => {
  const key = String(fmt == null ? 'png' : fmt).toLowerCase();
  const out = FORMAT_BY_NAME[key];
  if (!out) {
    throw new Error(`[@napi-rs/canvas no-avx shim] unsupported output format "${fmt}" (supported: png, jpeg, webp, raw)`);
  }
  return out;
};

// napi-rs uses 0-100 for encode() and 0-1 for toBuffer()/toDataURL(); skia-canvas uses 0-1.
const qualityOpts = (quality, scale) =>
  typeof quality === 'number' ? { quality: Math.min(1, Math.max(0, quality / scale)) } : {};

const isNapiStyleMime = (fmt) => typeof fmt === 'string' && (fmt.startsWith('image/') || fmt === 'raw');

const patchCanvas = (canvas) => {
  try {
    canvas.gpu = false;
  } catch (_) {
    /* ignore */
  }

  const skiaToBuffer = canvas.toBuffer.bind(canvas);
  const skiaToBufferSync = canvas.toBufferSync.bind(canvas);

  Object.defineProperties(canvas, {
    // napi-rs: async encode(format, quality 0-100) -> Promise<Buffer>
    encode: {
      configurable: true,
      value: (fmt, quality) => skiaToBuffer(toSkiaFormat(fmt), qualityOpts(quality, 100)),
    },
    encodeSync: {
      configurable: true,
      value: (fmt, quality) => skiaToBufferSync(toSkiaFormat(fmt), qualityOpts(quality, 100)),
    },
    // napi-rs: toBuffer('image/png', quality 0-1) is synchronous.
    // Keep skia-canvas' own async semantics for its native extension names ("png", "jpg", ...)
    // because skia-canvas internals (toURL) rely on them.
    toBuffer: {
      configurable: true,
      value: (fmt, opts) =>
        isNapiStyleMime(fmt)
          ? skiaToBufferSync(toSkiaFormat(fmt), qualityOpts(opts, 1))
          : skiaToBuffer(fmt, opts),
    },
    toDataURL: {
      configurable: true,
      value: (fmt = 'image/png', quality) => {
        const f = toSkiaFormat(fmt);
        const mime = f === 'jpg' ? 'image/jpeg' : `image/${f}`;
        return `data:${mime};base64,${skiaToBufferSync(f, qualityOpts(quality, 1)).toString('base64')}`;
      },
    },
  });

  return canvas;
};

const createCanvas = (width, height) => patchCanvas(new skia.Canvas(width, height));

// Allow both `new Canvas(w, h)` and `Canvas(w, h)`; instanceof checks still work.
function Canvas(width, height) {
  return createCanvas(width, height);
}
Canvas.prototype = skia.Canvas.prototype;

const GlobalFonts = {
  register(buffer, nameAlias) {
    const fs = require('node:fs');
    const os = require('node:os');
    const path = require('node:path');
    const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'napi-shim-font-')), 'font');
    fs.writeFileSync(file, buffer);
    return GlobalFonts.registerFromPath(file, nameAlias);
  },
  registerFromPath(fontPath, nameAlias) {
    try {
      return nameAlias ? skia.FontLibrary.use(nameAlias, [fontPath]) : skia.FontLibrary.use([fontPath]);
    } catch (_) {
      return null;
    }
  },
  loadFontsFromDir(_dir) {
    return 0;
  },
  has(name) {
    return skia.FontLibrary.has(name);
  },
  get families() {
    return skia.FontLibrary.families;
  },
};

exports.createCanvas = createCanvas;
exports.Canvas = Canvas;
exports.CanvasElement = Canvas;
exports.loadImage = skia.loadImage;
exports.Image = skia.Image;
exports.ImageData = skia.ImageData;
exports.Path2D = skia.Path2D;
exports.DOMMatrix = skia.DOMMatrix;
exports.DOMPoint = skia.DOMPoint;
exports.DOMRect = skia.DOMRect;
exports.GlobalFonts = GlobalFonts;
exports.clearAllCache = () => {};
exports.__noAvxShim = true;
