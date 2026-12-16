// Hurtige test uden netværk: npm test  (i mappen worker/)
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import worker, { ingestRaw, localClock, runSchedule, sendPendingCmr } from '../src/index.js';
import { buildCmrMail, htmlToText, textToHtml } from '../src/mail.js';

const fx = (n) => fs.readFileSync(new URL('./fixtures/' + n, import.meta.url));
const env = {
  SUPABASE_URL: 'https://x.supabase.co', SUPABASE_SERVICE_KEY: 'sb_secret_x', APP_URL: 'https://a.github.io/cmr',
  ALLOWED_SENDERS: 'dispo@test.dk', INBOUND_ADDRESSES: 'cmr-test@beersniffer.dk', MAIL_MODE: 'log',
};
const ORG = { id: 'o1', slug: 'test', name: 'Test', allowedSenders: [], confirmIngest: true };

// Fanger kald til Supabase og svarer som PostgREST
function mockFetch(answers) {
  const calls = [];
  globalThis.fetch = async (url, opt = {}) => {
    const u = new URL(url);
    const body = opt.body ? JSON.parse(opt.body) : null;
    calls.push({ path: u.pathname, search: u.search, body, headers: opt.headers });
    const key = u.pathname.replace('/rest/v1/', '');
    const a = typeof answers[key] === 'function' ? answers[key](body) : answers[key];
    return new Response(a === undefined ? null : JSON.stringify(a), { status: a === undefined ? 204 : 200 });
  };
  return calls;
}
const quiet = () => { const l = console.log; console.log = () => {}; return () => (console.log = l); };

test('rutemail: parses, vognmand findes, sendes til ingest_trip', async () => {
  const calls = mockFetch({
    'rpc/org_for_inbound': ORG,
    'rpc/ingest_trip': { trip_id: 't1', trip_no: '26I99990003', created: true, locked: false, driver_id: 'd1', assign_status: 'auto', shipments: 6 },
    drivers: [{ name: 'Chauffør A' }],
    mail_outbox: undefined,
  });
  const r = await ingestRaw(env, fx('trip2.eml'), { from: 'dispo@test.dk', to: 'cmr-test@beersniffer.dk' });
  assert.equal(r.status, 'ok');
  assert.equal(r.hauler, 'haul1@test.dk');
  const ing = calls.find((c) => c.path.endsWith('/ingest_trip'));
  assert.equal(ing.body.p.tripNo, '26I99990003');
  assert.equal(ing.body.p.shipments.length, 6);
  assert.equal(ing.body.p_dispo_email, 'dispo@test.dk');
  assert.equal(ing.body.p_org_id, 'o1');
  assert.equal(calls[0].body.p_address, 'cmr-test@beersniffer.dk', 'firmaet findes ud fra modtageradressen');
  assert.equal(ing.headers.apikey, 'sb_secret_x');
  assert.equal(ing.headers.authorization, undefined, 'ny nøgle sendes ikke som Bearer');
  const conf = calls.find((c) => c.path.endsWith('/mail_outbox'));
  assert.match(conf.body[0].subject, /modtaget · Chauffør A/);
  assert.equal(conf.body[0].org_id, 'o1');
  assert.match(conf.body[0].body, /dispo\.html#tur-t1/);
});

test('ukendt reg.nr. → "Hvem kører?" i stedet for kvittering', async () => {
  const calls = mockFetch({
    'rpc/org_for_inbound': ORG,
    'rpc/ingest_trip': { trip_id: 't2', trip_no: '26I99990001', created: true, locked: false, driver_id: null, assign_status: 'unassigned', asked_at: null },
    'rpc/queue_who_drives': true,
  });
  const r = await ingestRaw(env, fx('trip1.eml'), { to: 'cmr-test@beersniffer.dk' });
  assert.equal(r.asked, true);
  assert.equal(calls.find((c) => c.path.endsWith('/queue_who_drives')).body.p_app_url, 'https://a.github.io/cmr/');
  assert.ok(!calls.some((c) => c.path.endsWith('/mail_outbox')));
});

test('videresendt mail (VS:) og domæne-regel fra firmaets indstillinger', async () => {
  mockFetch({ 'rpc/org_for_inbound': { ...ORG, allowedSenders: ['@firma.dk'] }, 'rpc/ingest_trip': { trip_id: 't1', trip_no: '26I99990003', locked: true } });
  const raw = fx('trip2-forwarded.eml').toString().replace('dispo@test.dk', 'anden@firma.dk');
  const r = await ingestRaw(env, Buffer.from(raw), { to: 'cmr-test@beersniffer.dk' });
  assert.equal(r.status, 'ok');
  assert.equal(r.from, 'anden@firma.dk');
  assert.equal(r.hauler, null);
});

test('fremmed afsender afvises, almindelig mail er ikke en rutemail, ukendt adresse har intet firma', async () => {
  const calls = mockFetch({ 'rpc/org_for_inbound': ORG });
  assert.equal((await ingestRaw(env, fx('spoof.eml'), {})).status, 'rejected');
  assert.equal((await ingestRaw(env, fx('not-route.eml'), {})).status, 'not_route');
  assert.ok(calls.every((c) => c.path.endsWith('/org_for_inbound')), 'intet gemt i databasen');
  mockFetch({ 'rpc/org_for_inbound': null });
  assert.equal((await ingestRaw(env, fx('trip2.eml'), { to: 'ukendt@x.dk' })).status, 'no_org');
});

test('email-handler: afvis og videresend', async () => {
  mockFetch({ 'rpc/org_for_inbound': ORG });
  const msg = (file) => {
    const m = { from: 'x@y', to: 'cmr-test@beersniffer.dk', raw: new Response(fx(file)).body, rejected: null, forwarded: null };
    m.setReject = (r) => (m.rejected = r);
    m.forward = async (to) => (m.forwarded = to);
    return m;
  };
  const restore = quiet();
  const a = msg('spoof.eml'); await worker.email(a, env, { waitUntil() {} });
  const b = msg('not-route.eml'); await worker.email(b, { ...env, FORWARD_TO: 'me@gmail.com' }, { waitUntil() {} });
  restore();
  assert.match(a.rejected, /ikke godkendt/);
  assert.equal(b.forwarded, 'me@gmail.com');
});

test('CMR-mail: emne, tekst, vedhæftninger, Reply-To', () => {
  const m = buildCmrMail({
    id: 'c1', kind: 'nosig', files: ['tok/s/a.pdf', 'tok/s/b.jpg'], recipients: ['dispo@test.dk'], reason: 'refused', note: 'Lukket port',
    gps: '56.45,10.03', created_at: '2026-12-14T12:30:00Z',
    trip: { no: '26I99990003', truck: 'BC11AAA', trailer: 'BC22AAA', dispo_email: 'dispo@test.dk' },
    stop: { seq: 3, name: 'MODTAGER 3', postal: 'DK-8000 AARHUS', city: 'AARHUS', date: '2026-12-15' },
    shipment: { loading_ref: 'TRO-000002', pickup_name: 'AFSENDER 2', pickup_city: 'GENT', goods: { qty: 2, unit: 'CLL', kg: 1251 } },
    driver: { name: 'Marek Ø', hauler: 'Vognmand 1' },
    org: { name: 'Speditør A/S', from_name: null, reply_to: 'cmr@speditor.dk' },
  }, ['https://s/1', 'https://s/2']);
  assert.equal(m.fromName, 'CMR · Speditør A/S');
  assert.equal(m.subject, 'UDEN UNDERSKRIFT · CMR 26I99990003 · Ref TRO-000002 · AARHUS');
  assert.equal(m.replyTo, 'dispo@test.dk');
  assert.deepEqual(m.attachments.map((a) => a.name), ['NOSIG_26I99990003_TRO-000002_1.pdf', 'NOSIG_26I99990003_TRO-000002_2.jpg']);
  assert.match(m.text, /Stop 3: MODTAGER 3, DK-8000 AARHUS \(levering 15\.12\.2026\)/);
  assert.match(m.text, /Gods: 2 CLL · 1\.251 kg/);
  assert.match(m.text, /Indsendt: 14\.12\.2026.*13[.:]30/);
  assert.match(m.text, /maps\.google\.com\/\?q=56\.45,10\.03/);
});

test('tid i København og tidsplan', async () => {
  assert.deepEqual(localClock(new Date('2026-12-14T06:35:00Z')), { weekday: 'Mon', hour: 7, minute: 35 });
  assert.deepEqual(localClock(new Date('2026-07-01T05:35:00Z')), { weekday: 'Wed', hour: 7, minute: 35 }, 'sommertid');
  const calls = mockFetch({ 'rpc/pending_cmr': [], 'rpc/pending_mail': [], 'rpc/queue_digest': 0, 'rpc/queue_alerts': 0 });
  await runSchedule(env, new Date('2026-12-14T06:35:00Z'));
  assert.ok(calls.some((c) => c.path.endsWith('/queue_digest')), 'oversigt mandag 07:35');
  assert.ok(!calls.some((c) => c.path.endsWith('/queue_alerts')));
  calls.length = 0;
  await runSchedule({ ...env, ADMIN_EMAIL: 'me@x.dk' }, new Date('2026-12-14T09:05:00Z'));
  assert.equal(calls.find((c) => c.path.endsWith('/queue_alerts')).body.p_platform_email, 'me@x.dk', 'alarmer 10:05');
  calls.length = 0;
  await runSchedule(env, new Date('2026-12-19T06:35:00Z'));
  assert.ok(!calls.some((c) => c.path.endsWith('/queue_digest')), 'ingen oversigt lørdag');
});

test('html → tekst og tekst → html', () => {
  assert.equal(htmlToText('<p>Load:&nbsp;A</p><div>B<br>C</div>'), 'Load: A\nB\nC');
  assert.match(textToHtml('Se https://x.dk/a?b=1 <nu>'), /<a href="https:\/\/x\.dk\/a\?b=1">.*&lt;nu&gt;/);
});
test('company CMR goes to the route sender and optionally the shared inbox', async () => {
  const subject = {
    id: 'cmr-1', kind: 'cmr', trip: { no: '26I99990001', dispo_email: 'dispo@test.dk' },
    recipients: ['unrelated@example.com'], files: ['private/test.pdf'], created_at: '2026-12-15T12:00:00Z',
  };
  for (const inbox of ['', 'central@firma.dk', 'DISPO@TEST.DK']) {
    const calls = mockFetch({
      'rpc/pending_cmr': [subject],
      '/storage/v1/object/sign/cmr': [{ path: subject.files[0], signedURL: '/object/sign/cmr/fake' }],
      '/v3/smtp/email': { messageId: 'message' },
    });
    const result = await sendPendingCmr({
      ...env, MAIL_MODE: 'brevo', BREVO_API_KEY: 'test', MAIL_FROM: 'cmr@firma.dk',
      CMR_RECIPIENT_MODE: 'order_sender', CMR_SHARED_INBOX: inbox,
    });
    const sent = calls.filter(call => call.path === '/v3/smtp/email');
    assert.equal(result.sent, 1);
    assert.deepEqual(sent[0].body.to.map(({email}) => email),
      inbox === 'central@firma.dk' ? ['dispo@test.dk', 'central@firma.dk'] : ['dispo@test.dk']);
    assert.equal(sent[0].body.attachment.length, 1);
  }
});

test('/health?deep=1 giver 503, når køen hænger', async () => {
  mockFetch({ 'rpc/health': { db: 'ok', pendingCmr: 2, oldestPendingMinutes: 45, errors24h: 0 } });
  const r = await worker.fetch(new Request('https://w/health?deep=1'), env);
  assert.equal(r.status, 503);
  mockFetch({ 'rpc/health': { db: 'ok', pendingCmr: 0, oldestPendingMinutes: null, errors24h: 0 } });
  assert.equal((await worker.fetch(new Request('https://w/health?deep=1'), env)).status, 200);
  assert.equal(await (await worker.fetch(new Request('https://w/health'), env)).text(), 'ok');
});
test('v1.2 CMR routing uses only the original sender and that organization’s copies', async () => {
  const subject = {
    id: 'cmr-2', kind: 'cmr', trip: { no: '26I99990001', dispo_email: 'employee@example.com' },
    org: { cc_recipients: ['archive@example.com'] }, recipients: ['unrelated@example.com'],
    files: ['private/test.pdf'], created_at: '2026-12-15T12:00:00Z',
  };
  const responses = {
    'rpc/pending_cmr': [subject],
    '/storage/v1/object/sign/cmr': [{ path: subject.files[0], signedURL: '/object/sign/cmr/fake' }],
    '/v3/smtp/email': { messageId: 'message' },
  };
  const calls = mockFetch(responses);
  const result = await sendPendingCmr({
    ...env, MAIL_MODE: 'brevo', BREVO_API_KEY: 'test', MAIL_FROM: 'cmr@firma.dk',
    CMR_SHARED_INBOX: 'other-company@example.com',
  });
  assert.equal(result.sent, 1);
  assert.deepEqual(calls.find(call => call.path === '/v3/smtp/email').body.to.map(({email}) => email),
    ['employee@example.com', 'archive@example.com']);

  const logCalls = mockFetch(responses);
  const restore = quiet();
  try {
    assert.equal((await sendPendingCmr(env)).sent, 0);
    assert.ok(!logCalls.some(call => call.path.endsWith('/mark_cmr_sent')));
  } finally { restore(); }
});
