// Exercises every native code path that used to need AVX, the way Documenso uses it.
// Run from /app/apps/remix inside the image: node /test/smoke.mjs
import { createRequire } from 'node:module';

const require = createRequire('/app/apps/remix/package.json');
const results = [];
const step = async (name, fn) => {
  try {
    const detail = await fn();
    results.push(`PASS ${name}${detail ? ` (${detail})` : ''}`);
  } catch (err) {
    results.push(`FAIL ${name}: ${err?.stack || err}`);
  }
};

// 1. sharp: same operations as packages/lib/utils/images/*
const sharp = require('sharp');
await step('sharp versions', () => `sharp ${sharp.versions.sharp}, libvips ${sharp.versions.vips}`);
const jpeg = await sharp({ create: { width: 800, height: 600, channels: 3, background: '#3366ff' } })
  .jpeg({ quality: 80 })
  .toBuffer();
await step('sharp logo resize -> png', async () =>
  (await sharp(jpeg).resize(512, 512, { fit: 'inside' }).png().toBuffer()).length + ' bytes');
await step('sharp avatar -> jpeg', async () =>
  (await sharp(jpeg).resize(512, 512).toFormat('jpeg', { quality: 75 }).toBuffer()).length + ' bytes');
await step('sharp svg -> png (librsvg)', async () => {
  const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="200" height="80"><text x="10" y="50" font-size="30">Signed</text></svg>';
  return (await sharp(Buffer.from(svg)).toFormat('png').toBuffer()).length + ' bytes';
});
await step('sharp webp/gif/tiff round-trip', async () => {
  for (const f of ['webp', 'gif', 'tiff']) {
    const out = await sharp(jpeg).toFormat(f).toBuffer();
    await sharp(out).rotate(90).blur(1.5).sharpen().metadata();
  }
});

// 2. @napi-rs/canvas shim: same calls as server-only/ai/envelope/detect-fields
const napi = require('@napi-rs/canvas');
await step('@napi-rs/canvas shim active', () => {
  if (!napi.__noAvxShim) throw new Error('original @napi-rs/canvas binary is still installed');
});
await step('detect-fields flow (loadImage/createCanvas/encode)', async () => {
  const img = await napi.loadImage(jpeg);
  const canvas = napi.createCanvas(400, 300);
  const ctx = canvas.getContext('2d');
  ctx.drawImage(img, 0, 0, 400, 300);
  ctx.fillStyle = '#000000';
  ctx.fillRect(10, 10, 100, 50);
  const out = await canvas.encode('jpeg');
  const meta = await sharp(out).metadata();
  if (meta.format !== 'jpeg' || meta.width !== 400) throw new Error(JSON.stringify(meta));
  const png = canvas.toBuffer('image/png');
  if (!Buffer.isBuffer(png)) throw new Error('toBuffer(mime) must be sync');
  return `${out.length} byte jpeg`;
});

// 3. pdfjs-dist: module load require()s @napi-rs/canvas, then render a page with its default NodeCanvasFactory
await step('pdfjs-dist render page (default canvas factory)', async () => {
  const pdfjs = await import(require.resolve('pdfjs-dist/legacy/build/pdf.mjs'));
  const pdfBytes = makePdf();
  const doc = await pdfjs.getDocument({ data: pdfBytes, disableFontFace: true, verbosity: 0 }).promise;
  const page = await doc.getPage(1);
  const viewport = page.getViewport({ scale: 1.5 });
  const canvas = napi.createCanvas(viewport.width, viewport.height);
  await page.render({ canvas, canvasContext: canvas.getContext('2d'), viewport }).promise;
  const out = await canvas.encode('png');
  await doc.destroy();
  return `${doc.numPages} page, ${Math.round(viewport.width)}x${Math.round(viewport.height)}, ${out.length} byte png`;
});

console.log(results.join('\n'));
process.exit(results.some((r) => r.startsWith('FAIL')) ? 1 : 0);

function makePdf() {
  const objs = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
    null,
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
  ];
  const stream = 'BT /F1 24 Tf 40 100 Td (No AVX here) Tj ET 0 0 1 rg 40 40 120 30 re f';
  objs[3] = `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`;
  let pdf = '%PDF-1.4\n';
  const offsets = [];
  objs.forEach((o, i) => {
    offsets.push(pdf.length);
    pdf += `${i + 1} 0 obj\n${o}\nendobj\n`;
  });
  const xref = pdf.length;
  pdf += `xref\n0 ${objs.length + 1}\n0000000000 65535 f \n`;
  for (const off of offsets) pdf += `${String(off).padStart(10, '0')} 00000 n \n`;
  pdf += `trailer\n<< /Size ${objs.length + 1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
  return new Uint8Array(Buffer.from(pdf, 'latin1'));
}
