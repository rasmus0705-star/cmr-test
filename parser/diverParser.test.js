// Kør:  node parser/diverParser.test.js
// Ingen afhængigheder. Fixtures er anonymiserede kopier af tre rigtige rutemails.
const fs = require('fs');
const path = require('path');
const assert = require('assert');
const { parseDiver } = require('./diverParser');

function load(name) {
  const raw = fs.readFileSync(path.join(__dirname, 'fixtures', name), 'utf8');
  const [head, ...rest] = raw.split('\n\n');
  return parseDiver(head.replace(/^Subject:\s*/, ''), rest.join('\n\n'));
}

const tests = {
  'trip1: én sending, ét stop med tidsvindue'() {
    const r = load('trip1.txt');
    assert.strictEqual(r.tripNo, '26I99990001');
    assert.deepStrictEqual(r.vehicles.ids, ['E1111AA']);
    assert.strictEqual(r.km, 1017);
    assert.strictEqual(r.stops.length, 1);
    assert.strictEqual(r.stops[0].date, '2026-12-14');
    assert.strictEqual(r.stops[0].from, '06:00');
    assert.strictEqual(r.stops[0].place.city, 'RANDERS');
    assert.strictEqual(r.shipments.length, 1);
    assert.strictEqual(r.shipments[0].loadingRef, '1000001');
    assert.strictEqual(r.shipments[0].stopSeq, 1);
    assert.deepStrictEqual(r.warnings, []);
  },
  'trip2: 6 sendinger på 3 stop, 2 stop uden dato'() {
    const r = load('trip2.txt');
    assert.strictEqual(r.tripNo, '26I99990003');
    assert.deepStrictEqual(r.vehicles.ids, ['BC11AAA', 'BC22AAA']);
    assert.strictEqual(r.loads.length, 4);
    assert.strictEqual(r.stops.length, 3);
    assert.strictEqual(r.shipments.length, 6);
    const perStop = [1, 2, 3].map(s => r.shipments.filter(x => x.stopSeq === s).length);
    assert.deepStrictEqual(perStop, [1, 2, 3]); // Mølldrup 1, Mariager 2, Aarhus 3
    assert.strictEqual(r.stops[0].place.city, 'MØLDRUP');
    assert.deepStrictEqual(r.stops.map(s => s.dateEstimated), [false, true, true]);
    assert.deepStrictEqual(r.stops.map(s => s.date), ['2026-12-15', '2026-12-15', '2026-12-15']);
    assert.deepStrictEqual(r.shipments.filter(x => x.stopSeq === 3).map(x => x.loadingRef), ['TRO-000001', 'TRO-000002', 'TRO-000003']);
    assert.strictEqual(r.shipments.filter(x => !x.loadingRef).length, 2);
    assert.strictEqual(new Set(r.shipments.map(x => x.key)).size, 6);
    assert.strictEqual(r.loads[1].comment, 'ANNOUNCE AT WAREHOUSE 35');
    assert.deepStrictEqual(r.warnings, []);
  },
  'trip2 videresendt fra Outlook (VS: + header + hilsen) giver samme resultat'() {
    const a = load('trip2.txt'), b = load('trip2-forwarded.txt');
    assert.deepStrictEqual(b, a);
  },
  'trip3: ingen referencer, dato i fortiden'() {
    const r = load('trip3.txt');
    assert.strictEqual(r.tripNo, '26I99990009');
    assert.deepStrictEqual(r.vehicles.ids, ['AAA111', 'ZZ111']);
    assert.strictEqual(r.stops[0].date, '2026-12-11');
    assert.deepStrictEqual([r.stops[0].from, r.stops[0].to], ['07:00', '12:00']);
    assert.strictEqual(r.stops[0].place.city, 'KOLDING');
    assert.strictEqual(r.shipments.length, 1);
    assert.strictEqual(r.shipments[0].loadingRef, null);
    assert.strictEqual(r.shipments[0].goods.kg, 0);
    assert.strictEqual(r.loads[0].comment, 'L10000001/TEST1234567');
  },
  'ikke en rutemail giver fejl'() {
    assert.throws(() => parseDiver('Hej', 'Bare en almindelig mail'));
  }
};

let fail = 0;
for (const [name, fn] of Object.entries(tests)) {
  try { fn(); console.log('OK   ' + name); }
  catch (e) { fail++; console.log('FEJL ' + name + '\n     ' + e.message.split('\n')[0]); }
}
console.log(fail ? `\n${fail} test(s) fejlede` : '\nAlle tests bestået');
process.exit(fail ? 1 : 0);
