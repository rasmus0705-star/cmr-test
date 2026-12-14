/*
 * CMR-PDF: laver én PDF ud af et eller flere JPEG-billeder (én side pr. billede, A4).
 * Ingen afhængigheder og virker offline: JPEG-data lægges direkte i PDF'en (DCTDecode), så billedet ikke komprimeres igen.
 *
 *   const pdf = await CMRPDF.fromImages([blob1, blob2], { title: 'CMR 26I99990003 TRO-000001' });  // → Blob (application/pdf)
 *
 * Billeder kan være Blob/File (JPEG), data-URL'er ('data:image/jpeg;base64,…') eller Uint8Array.
 * PNG eller andet konverteres til JPEG via canvas.
 */
(function (root) {
  'use strict';
  var A4 = [595.28, 841.89], MARGIN = 18;
  var enc = new TextEncoder();

  function toBytes(src) {
    if (src instanceof Uint8Array) return Promise.resolve(src);
    if (typeof src === 'string' && src.indexOf('data:') === 0) {
      var b64 = src.split(',')[1], bin = atob(b64), out = new Uint8Array(bin.length);
      for (var i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
      return Promise.resolve(out);
    }
    if (src && typeof src.arrayBuffer === 'function') return src.arrayBuffer().then(function (b) { return new Uint8Array(b); });
    return Promise.reject(new Error('Ukendt billedformat'));
  }

  // Bredde, højde og farvekomponenter fra JPEG'ens SOF-markør
  function jpegInfo(b) {
    if (b[0] !== 0xFF || b[1] !== 0xD8) return null;
    var i = 2;
    while (i < b.length - 8) {
      if (b[i] !== 0xFF) { i++; continue; }
      var m = b[i + 1];
      if (m === 0xD8 || m === 0x01 || (m >= 0xD0 && m <= 0xD7)) { i += 2; continue; }
      var len = (b[i + 2] << 8) | b[i + 3];
      if (m >= 0xC0 && m <= 0xCF && m !== 0xC4 && m !== 0xC8 && m !== 0xCC) {
        return { h: (b[i + 5] << 8) | b[i + 6], w: (b[i + 7] << 8) | b[i + 8], comps: b[i + 9] };
      }
      i += 2 + len;
    }
    return null;
  }

  function reencode(bytes) {   // PNG/WebP m.m. → JPEG
    return new Promise(function (resolve, reject) {
      var url = URL.createObjectURL(new Blob([bytes]));
      var img = new Image();
      img.onload = function () {
        var c = document.createElement('canvas');
        c.width = img.naturalWidth; c.height = img.naturalHeight;
        var ctx = c.getContext('2d'); ctx.fillStyle = '#fff'; ctx.fillRect(0, 0, c.width, c.height); ctx.drawImage(img, 0, 0);
        URL.revokeObjectURL(url);
        c.toBlob(function (b) { b ? toBytes(b).then(resolve) : reject(new Error('Kunne ikke konvertere billedet')); }, 'image/jpeg', 0.85);
      };
      img.onerror = function () { URL.revokeObjectURL(url); reject(new Error('Kunne ikke læse billedet')); };
      img.src = url;
    });
  }

  function pdfString(s) {
    var map = { 'Æ': 'AE', 'æ': 'ae', 'Ø': 'O', 'ø': 'o', 'Å': 'A', 'å': 'a', 'ß': 'ss', 'Ł': 'L', 'ł': 'l' };
    return '(' + String(s || '').replace(/[ÆæØøÅåßŁł]/g, function (c) { return map[c]; }).normalize('NFKD').replace(/[^\x20-\x7e]/g, '').replace(/([\\()])/g, '\\$1') + ')';
  }
  function pdfDate(d) {
    var p = function (n) { return (n < 10 ? '0' : '') + n; };
    return 'D:' + d.getUTCFullYear() + p(d.getUTCMonth() + 1) + p(d.getUTCDate()) + p(d.getUTCHours()) + p(d.getUTCMinutes()) + p(d.getUTCSeconds()) + 'Z';
  }

  function build(images, opts) {
    var chunks = [], offsets = [], pos = 0;
    function put(x) { var u = typeof x === 'string' ? enc.encode(x) : x; chunks.push(u); pos += u.length; }
    function obj(n, body) { offsets[n] = pos; put(n + ' 0 obj\n'); body(); put('\nendobj\n'); }

    var n = images.length, pagesStart = 3, kids = [];
    for (var k = 0; k < n; k++) kids.push((pagesStart + k * 3) + ' 0 R');
    var infoNo = pagesStart + n * 3;

    put('%PDF-1.4\n%\xE2\xE3\xCF\xD3\n');
    obj(1, function () { put('<< /Type /Catalog /Pages 2 0 R >>'); });
    obj(2, function () { put('<< /Type /Pages /Kids [' + kids.join(' ') + '] /Count ' + n + ' >>'); });

    images.forEach(function (im, idx) {
      var pageNo = pagesStart + idx * 3, imgNo = pageNo + 1, contNo = pageNo + 2;
      var landscape = im.w > im.h * 1.15;
      var pw = landscape ? A4[1] : A4[0], ph = landscape ? A4[0] : A4[1];
      var scale = Math.min((pw - 2 * MARGIN) / im.w, (ph - 2 * MARGIN) / im.h);
      var w = im.w * scale, h = im.h * scale, x = (pw - w) / 2, y = (ph - h) / 2;
      var cs = im.comps === 1 ? '/DeviceGray' : im.comps === 4 ? '/DeviceCMYK /Decode [1 0 1 0 1 0 1 0]' : '/DeviceRGB';
      var content = 'q ' + w.toFixed(2) + ' 0 0 ' + h.toFixed(2) + ' ' + x.toFixed(2) + ' ' + y.toFixed(2) + ' cm /Im0 Do Q';

      obj(pageNo, function () {
        put('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ' + pw + ' ' + ph + '] /Resources << /XObject << /Im0 ' + imgNo +
            ' 0 R >> >> /Contents ' + contNo + ' 0 R >>');
      });
      obj(imgNo, function () {
        put('<< /Type /XObject /Subtype /Image /Width ' + im.w + ' /Height ' + im.h + ' /ColorSpace ' + cs +
            ' /BitsPerComponent 8 /Filter /DCTDecode /Length ' + im.bytes.length + ' >>\nstream\n');
        put(im.bytes); put('\nendstream');
      });
      obj(contNo, function () { put('<< /Length ' + content.length + ' >>\nstream\n' + content + '\nendstream'); });
    });

    obj(infoNo, function () {
      put('<< /Producer (CMR-app) /Title ' + pdfString(opts.title) + ' /CreationDate (' + pdfDate(new Date()) + ') >>');
    });

    var xref = pos, size = infoNo + 1, lines = ['xref', '0 ' + size, '0000000000 65535 f '];
    for (var i = 1; i < size; i++) lines.push(String(offsets[i]).padStart(10, '0') + ' 00000 n ');
    put(lines.join('\n') + '\ntrailer\n<< /Size ' + size + ' /Root 1 0 R /Info ' + infoNo + ' 0 R >>\nstartxref\n' + xref + '\n%%EOF\n');
    return new Blob(chunks, { type: 'application/pdf' });
  }

  function fromImages(list, opts) {
    opts = opts || {};
    if (!list || !list.length) return Promise.reject(new Error('Ingen billeder'));
    return Promise.all(list.map(function (src) {
      return toBytes(src).then(function (b) {
        var info = jpegInfo(b);
        if (info) return { bytes: b, w: info.w, h: info.h, comps: info.comps };
        return reencode(b).then(function (j) { var i2 = jpegInfo(j); return { bytes: j, w: i2.w, h: i2.h, comps: i2.comps }; });
      });
    })).then(function (imgs) { return build(imgs, opts); });
  }

  var api = { fromImages: fromImages, _jpegInfo: jpegInfo };
  if (typeof module !== 'undefined' && module.exports) module.exports = api; else root.CMRPDF = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
