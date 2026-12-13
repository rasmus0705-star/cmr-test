/**
 * Parser til Diver-rutemails ("Driver Instruction Trip <turnr>").
 *
 * Virker uden afhængigheder i Node, browser og Google Apps Script (V8).
 *
 *   parseDiver(subject, plainBody) -> {
 *     tripNo, vehicles:{truck,trailer,other,ids[]}, km,
 *     loads:[...], stops:[...], shipments:[...], warnings:[...]
 *   }
 *
 * Regler (se SPEC-cmr-test-v1.md, afsnit 3):
 *  - Turnr. (= chartek nr.) tages fra emnet, ellers fra brødteksten.
 *  - Køretøjslinjen er den sidste ikke-tomme linje før "Load:":  trækker / trailer / andet ID
 *  - Hver "Delivery:"-blok er et stop. Hver "Cargo:"-linje er en sending (= én CMR).
 *  - Sendingens nøgle er Loading ref. Mangler den: afsender > destination (+ løbenr.).
 *  - En sending kobles til stoppet, hvis postnr./by matcher Destination. Er der flere kandidater,
 *    bruges Loading ref = Delivery Mark and No som tiebreak.
 *  - Stop uden dato får turens seneste kendte leveringsdato og dateEstimated = true.
 *  - Videresendte mails (VS:/FW:, Outlook-header, hilsen øverst) håndteres.
 */
(function (root) {
  'use strict';

  var norm = function (s) { return String(s || '').toUpperCase().replace(/[^A-Z0-9]/g, ''); };

  var RX = {
    trip: /Driver Instruction Trip\s+([A-Z0-9]+)/i,
    km: /Trip in KM:\s*(\d+)/i,
    date: /(\d{4})\/(\d{2})\/(\d{2})(?:\s+(\d{1,2}):(\d{2}):\d{2}\s*-\s*(\d{1,2}):(\d{2}):\d{2})?/,
    cargo: /^Cargo:\s*([\d.,]+)\s+(\S+)\s*\/\s*([\d.,]+)\s*KG\s*\/\s*([\d.,]+)\s*L/im,
    postal: /^([A-Z]{2})-(\d{4,5}(?:\s?[A-Z]{2})?)\s+(.+)$/,
    blockStart: /^(?=Loading:|Delivery:|:\s)/m,
    markLine: /^(Pickup|Delivery) Mark and No:/i
  };

  function field(block, name) {
    var m = new RegExp('^' + name + ':[ \\t]*(.*)$', 'im').exec(block);
    return m ? m[1].trim() : '';
  }

  function pad2(n) { return String(n).length < 2 ? '0' + n : String(n); }

  function parseWhen(head) {
    var d = RX.date.exec(head);
    if (!d) return { date: null, from: null, to: null };
    return {
      date: d[1] + '-' + d[2] + '-' + d[3],
      from: d[4] ? pad2(d[4]) + ':' + d[5] : null,
      to: d[6] ? pad2(d[6]) + ':' + d[7] : null
    };
  }

  function parsePostal(line) {
    var m = RX.postal.exec(String(line || '').trim());
    return m ? { country: m[1], zip: m[2], city: m[3].trim() } : { country: null, zip: null, city: String(line || '').trim() };
  }

  /** Navn, gade og postnr.-linje fra linjerne efter blokkens overskrift. */
  function parseAddress(lines) {
    var addr = [];
    for (var i = 0; i < lines.length; i++) {
      if (RX.markLine.test(lines[i])) break;
      if (lines[i].trim() !== '') addr.push(lines[i].trim());
    }
    var pIdx = -1;
    for (var k = addr.length - 1; k >= 0; k--) { if (/^[A-Z]{2}-/.test(addr[k])) { pIdx = k; break; } }
    if (pIdx < 0) return { name: addr[0] || '', street: addr.slice(1).join(', '), postal: '', place: parsePostal('') };
    return { name: pIdx > 0 ? addr[0] : '', street: addr.slice(1, pIdx).join(', '), postal: addr[pIdx], place: parsePostal(addr[pIdx]) };
  }

  function num(s) { var n = parseFloat(String(s).replace(',', '.')); return isNaN(n) ? null : n; }

  function parseDiver(subject, body) {
    var warnings = [];
    var text = String(body || '').replace(/\r\n?/g, '\n').replace(/ /g, ' ');

    var tm = RX.trip.exec(subject || '') || RX.trip.exec(text);
    if (!tm) throw new Error('Ikke en Diver-rutemail: turnummer mangler');
    var tripNo = tm[1].toUpperCase();

    var lines = text.split('\n');
    var loadIdx = -1;
    for (var i = 0; i < lines.length; i++) { if (/^\s*Load:/.test(lines[i])) { loadIdx = i; break; } }
    if (loadIdx < 0) throw new Error('Ikke en Diver-rutemail: linjen "Load:" mangler');

    // Køretøjslinjen: sidste ikke-tomme linje før "Load:"
    var vehicles = { truck: '', trailer: '', other: '', ids: [] };
    for (var j = loadIdx - 1; j >= 0; j--) {
      if (lines[j].trim() === '') continue;
      if (lines[j].indexOf('/') >= 0) {
        var parts = lines[j].split('/').map(function (s) { return s.trim(); });
        vehicles.truck = parts[0] || ''; vehicles.trailer = parts[1] || ''; vehicles.other = parts[2] || '';
        vehicles.ids = [vehicles.truck, vehicles.trailer, vehicles.other].map(norm).filter(Boolean);
      } else warnings.push('Køretøjslinje ikke fundet før "Load:"');
      break;
    }
    if (!vehicles.ids.length) warnings.push('Ingen køretøjs-ID i mailen');

    var kmM = RX.km.exec(text);
    var routeText = lines.slice(loadIdx).join('\n');
    var blocks = routeText.split(RX.blockStart);

    var loads = [], stops = [];
    blocks.forEach(function (b) {
      var bl = b.replace(/\s+$/, '').split('\n');
      var head = bl[0] || '';
      if (/^Loading:/.test(head) || /^Delivery:/.test(head)) {
        var when = parseWhen(head), adr = parseAddress(bl.slice(1));
        if (/^Loading:/.test(head)) {
          var load = {
            seq: loads.length + 1, date: when.date, from: when.from, to: when.to,
            name: adr.name, street: adr.street, postal: adr.postal, place: adr.place,
            mark: field(b, 'Pickup Mark and No'), comment: field(b, 'Pickup Comment'), cargo: []
          };
          b.split(/^(?=Cargo:)/m).slice(1).forEach(function (cb) {
            var c = RX.cargo.exec(cb);
            if (!c) { warnings.push('Cargo-linje kunne ikke læses ved ' + load.name); return; }
            load.cargo.push({
              qty: num(c[1]), unit: c[2], kg: num(c[3]), ldm: num(c[4]),
              content: field(cb, 'Content'), ref: field(cb, 'Loading ref'), dest: field(cb, 'Destination')
            });
          });
          loads.push(load);
        } else {
          stops.push({
            seq: stops.length + 1, date: when.date, from: when.from, to: when.to, dateEstimated: false,
            name: adr.name, street: adr.street, postal: adr.postal, place: adr.place,
            mark: field(b, 'Delivery Mark and No'), comment: field(b, 'Delivery Comment')
          });
        }
      }
      // ": VIANL2 (ref: )" og andet ignoreres
    });

    if (!stops.length) warnings.push('Ingen Delivery-blokke');

    // Manglende leveringsdato -> turens seneste kendte dato, markeret som estimeret
    var known = stops.filter(function (s) { return s.date; }).map(function (s) { return s.date; }).sort();
    stops.forEach(function (s) {
      if (!s.date) {
        s.dateEstimated = true;
        s.date = known.length ? known[known.length - 1] : null;
        if (!s.date) warnings.push('Stop ' + s.seq + ' (' + s.name + ') har ingen dato');
      }
    });

    // Sendinger = Cargo-linjer
    var shipments = [], seen = {};
    loads.forEach(function (ld) {
      ld.cargo.forEach(function (c) {
        var cand = [];
        stops.forEach(function (s, idx) { if (norm(s.postal) === norm(c.dest)) cand.push(idx); });
        if (cand.length > 1 && c.ref) {
          var byRef = cand.filter(function (idx) { return norm(stops[idx].mark) === norm(c.ref); });
          if (byRef.length) cand = byRef;
        }
        var base = c.ref ? 'REF:' + norm(c.ref) : 'PU:' + norm(ld.name) + '>' + norm(c.dest);
        seen[base] = (seen[base] || 0) + 1;
        var key = seen[base] > 1 ? base + '#' + seen[base] : base;
        if (cand.length !== 1) warnings.push('Sending ' + (c.ref || key) + ': ' + (cand.length ? 'flere' : 'intet') + ' matchende stop for ' + c.dest);
        shipments.push({
          key: key, loadingRef: c.ref || null,
          pickup: { seq: ld.seq, name: ld.name, postal: ld.postal, city: ld.place.city, date: ld.date },
          goods: { qty: c.qty, unit: c.unit, kg: c.kg, ldm: c.ldm, content: c.content },
          dest: c.dest,
          stopSeq: cand.length ? stops[cand[0]].seq : null,
          stopAmbiguous: cand.length !== 1
        });
      });
    });

    return {
      tripNo: tripNo, vehicles: vehicles, km: kmM ? parseInt(kmM[1], 10) : null,
      loads: loads, stops: stops, shipments: shipments, warnings: warnings
    };
  }

  var api = { parseDiver: parseDiver, norm: norm };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else { root.parseDiver = parseDiver; root.normId = norm; }
})(typeof globalThis !== 'undefined' ? globalThis : this);
