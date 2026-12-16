// CMR-app · Cloudflare Worker v1.2
//
//  email()     Rutemail ind (Cloudflare Email Routing → denne Worker) → find firma ud fra modtageradressen → parse → Supabase
//  scheduled() Hvert minut: send CMR-mails og beskeder. 07:30 hverdage: daglig oversigt. Hver time 09–16 hverdage: alarmer.
//              03:15: sletning efter hvert firmas frister.
//  fetch()     /health (?deep=1 tjekker også databasen og køen)  ·  POST /ingest og POST /run (kun test, kræver TEST_TOKEN)
//
// Hemmeligheder (wrangler secret put …): SUPABASE_SERVICE_KEY, BREVO_API_KEY, TEST_TOKEN (valgfri)
// Variabler (wrangler.toml [vars]): se wrangler.toml

import PostalMime from 'postal-mime';
import parser from '../../parser/diverParser.js';
import { supabase } from './supabase.js';
import { sendMail, htmlToText, buildCmrMail } from './mail.js';

const { parseDiver } = parser;
const TZ = 'Europe/Copenhagen';
const MAX_INBOUND = 1024 * 1024;

// ---------- Mail ind ----------------------------------------------------

function senderAllowed(addr, list) {
  const a = String(addr || '').toLowerCase().trim();
  if (!a) return false;
  const rules = Array.isArray(list) ? list : String(list || '').split(',');
  return rules.map((s) => String(s).trim().toLowerCase()).filter(Boolean)
    .some((rule) => (rule.startsWith('@') ? a.endsWith(rule) : a === rule));
}

function header(mail, name) {
  const h = (mail.headers || []).find((x) => x.key === name.toLowerCase());
  return h ? String(h.value) : '';
}

/**
 * Behandler én rå mail. Returnerer { status, … }:
 *  ok · no_org (ukendt modtageradresse) · rejected (afsender ikke godkendt) · ignored (autosvar) · not_route (ikke en rutemail) · error
 */
export async function ingestRaw(env, raw, envelope = {}) {
  const mail = await PostalMime.parse(raw);
  const from = String((mail.from && mail.from.address) || envelope.from || '').toLowerCase();
  const own = String(envelope.to || String(env.INBOUND_ADDRESSES || '').split(',')[0] || '').trim().toLowerCase();
  const legacyPilot = env.PILOT_GATEWAY_URL && env.PILOT_ORGS !== '1';
  const directDb = legacyPilot ? null : supabase(env);

  // Firmaet findes ud fra den adresse, mailen er sendt til. Afsenderreglerne står i firmaets indstillinger.
  const org = legacyPilot ? {slug:'test'} : await directDb.rpc('org_for_inbound', { p_address: own });
  if (!org) return { status: 'no_org', from, to: own };
  const allowed = org.allowedSenders && org.allowedSenders.length ? org.allowedSenders : env.ALLOWED_SENDERS;
  if (!senderAllowed(from, allowed)) return { status: 'rejected', from, org: org.slug };
  if (env.PILOT_GATEWAY_URL && envelope.from) {
    // PostalMime preserves the order of the fields as received from Cloudflare.
    const auth = header(mail, 'authentication-results');
    const cloudflare = /^mx\.cloudflare\.net\s*;/i.test(auth);
    const dmarc = /(?:^|;)\s*dmarc\s*=\s*pass(?=\s|;|$)/i.test(auth);
    if (!cloudflare || !dmarc) return { status: 'rejected', from, reason: 'dmarc' };
  } else if (env.REQUIRE_DMARC === '1') {
    const auth = (header(mail, 'arc-authentication-results') + ' ' + header(mail, 'authentication-results')).toLowerCase();
    if (!/dmarc=pass/.test(auth)) return { status: 'rejected', from, reason: 'dmarc' };
  }
  const auto = header(mail, 'auto-submitted').toLowerCase();
  if ((auto && auto !== 'no') || /^(automatisk svar|automatic reply|out of office|abwesend)/i.test(mail.subject || '')) {
    return { status: 'ignored', from };
  }

  const subject = mail.subject || '';
  const text = mail.text && mail.text.trim() ? mail.text : htmlToText(mail.html);
  let parsed;
  try {
    parsed = parseDiver(subject, text);
  } catch (e) {
    return { status: 'not_route', from, error: e.message };
  }

  // Vognmand = første modtager (To, så Cc), som hverken er appen selv eller afsenderen
  const ownList = [own, ...String(env.INBOUND_ADDRESSES || '').split(',')].map((s) => s.trim().toLowerCase()).filter(Boolean);
  const hauler = [...(mail.to || []), ...(mail.cc || [])]
    .map((x) => String(x.address || '').toLowerCase())
    .find((a) => a && a !== from && !ownList.includes(a)) || null;

  const db = directDb || supabase(env);
  const res = await db.rpc('ingest_trip', {
    p: parsed, p_dispo_email: from, p_hauler_email: hauler, p_subject: subject, p_body: text, ...(org.id ? { p_org_id: org.id } : {}),
  });

  let asked = false;
  if (res.assign_status === 'unassigned' && !res.locked && !res.asked_at) {
    asked = await db.rpc('queue_who_drives', { p_trip_id: res.trip_id, p_app_url: appUrl(env) });
  }

  const confirm = org.confirmIngest ?? env.CONFIRM_INGEST === '1';
  if (confirm && !asked && !res.locked) {   // låst tur: databasen giver selv besked ved nyt reg.nr.
    const who = res.driver_id
      ? await db.driverName(res.driver_id) || '?'
      : 'ingen (skal vælges)';
    const lines = [
      `Tur ${res.trip_no} er ${res.created ? 'oprettet' : 'opdateret'} i CMR-appen.`,
      '',
      `Reg.nr.: ${parsed.vehicles.ids.join(' / ') || '(mangler)'}`,
      `Sendinger: ${res.shipments} på ${parsed.stops.length} stop`,
      `Chauffør: ${who}`,
      ...(parsed.warnings.length ? ['', 'Advarsler fra læsningen af mailen:', ...parsed.warnings.map((w) => '• ' + w)] : []),
    ];
    lines.push('', `Åbn turen: ${appUrl(env)}dispo.html#tur-${res.trip_id}`);
    const message = { to:from, subject:`Tur ${res.trip_no} modtaget · ${who}`, body:lines.join('\n') };
    await db.enqueueIngestConfirmation(message, org.id);
  }

  return { status: 'ok', org: org.slug, from, hauler, tripNo: res.trip_no, tripId: res.trip_id, created: res.created,
           locked: res.locked, assign: res.assign_status, asked, warnings: parsed.warnings };
}

function appUrl(env) {
  const u = String(env.APP_URL || '').trim();
  return u.endsWith('/') ? u : u + '/';
}

// ---------- Mail ud -----------------------------------------------------

export async function sendPendingCmr(env, limit = 5) {
  if (env.MAIL_MODE === 'hold') return { found: 0, sent: 0 };
  const db = supabase(env);
  const list = (await db.rpc('pending_cmr', { p_limit: limit })) || [];
  let sent = 0;
  for (const c of list) {
    try {
      const urls = await db.signedUrls(c.files, 86400);
      const message = buildCmrMail(c, urls);
      if (c.org || env.CMR_RECIPIENT_MODE === 'order_sender') {
        const sender = c.trip.dispo_email;
        if (!sender || (!c.org && !senderAllowed(sender, env.ALLOWED_SENDERS))) {
          throw new Error('Ordren mangler en godkendt afsenderadresse');
        }
        message.to = [sender, ...(c.org?.cc_recipients || []), c.org ? null : env.CMR_SHARED_INBOX].filter(Boolean);
      }
      const result = await sendMail(env, message);
      if (result?.mode === 'log') continue;
      await db.rpc('mark_cmr_sent', { p_id: c.id, p_ok: true });
      sent++;
    } catch (e) {
      console.error('CMR-mail fejlede', c.id, e.message);
      await db.rpc('mark_cmr_sent', { p_id: c.id, p_ok: false, p_error: String(e.message).slice(0, 500) });
    }
  }
  return { found: list.length, sent };
}

async function sendPilotTestCmr(env) {
  const {PILOT_ONE_SHOT_TRIP:trip, PILOT_ONE_SHOT_REF:referenceList} = env;
  const references = new Set(String(referenceList || '').split(',').map(ref => ref.trim()).filter(Boolean));
  const approvedSenders = new Set(String(env.ALLOWED_SENDERS || '').toLowerCase().split(',').map(email => email.trim()).filter(email => /^[^@]+@[^@]+$/.test(email)));
  if (!env.PILOT_GATEWAY_URL || !trip || !references.size || !approvedSenders.size) return {found:0,sent:0};

  const db = supabase(env);
  const documents = await db.rpc('pending_cmr', {p_limit:10});
  let sent = 0;
  for (const ref of references) {
    const candidates = documents.filter(c => c.trip.no === trip && c.shipment.loading_ref === ref);
    if (candidates.length !== 1) continue;

    const [document] = candidates;
    const recipient = document.trip.dispo_email;
    if (!approvedSenders.has(recipient) ||
        !['cmr','nosig'].includes(document.kind) || document.files.length !== 1 || !document.files[0].endsWith('.pdf') ||
        document.recipients.length !== 1 || document.recipients[0] !== recipient) continue;
    try {
      const urls = await db.signedUrls(document.files);
      const claimed = await db.rpc('claim_test_cmr', {p_id:document.id,trip,ref,recipient});
      if (!claimed) continue;

      // Keep the claim if delivery is ambiguous so the schedule cannot send a duplicate.
      await sendMail({...env, MAIL_MODE:'cloudflare', PILOT_MAIL_TO:recipient}, buildCmrMail(document, urls));
      await db.rpc('mark_cmr_sent', {p_id:document.id,p_ok:true});
      sent++;
    } catch (error) {
      console.error('Pilot CMR send failed', document.id, error.code || error.name);
    }
  }
  return {found:sent,sent};
}

export async function flushOutbox(env, limit = 10) {
  if (env.MAIL_MODE === 'hold') return { found: 0, sent: 0 };
  const db = supabase(env);
  const list = (await db.rpc('pending_mail', { p_limit: limit })) || [];
  let sent = 0;
  for (const m of list) {
    try {
      await sendMail(env, { to: m.to_emails, subject: m.subject, text: m.body, fromName: m.from_name || undefined,
                            replyTo: m.reply_to || env.ADMIN_EMAIL || undefined });
      await db.rpc('mark_mail_sent', { p_id: m.id, p_ok: true });
      sent++;
    } catch (e) {
      console.error('Besked fejlede', m.id, e.message);
      await db.rpc('mark_mail_sent', { p_id: m.id, p_ok: false, p_error: String(e.message).slice(0, 500) });
    }
  }
  return { found: list.length, sent };
}

// ---------- Oprydning (GDPR) – fristerne står i hvert firmas indstillinger ----

export async function purge(env) {
  const db = supabase(env);
  const due = (await db.rpc('files_to_purge', {})) || [];
  if (due.length) {
    await db.removeFiles(due.flatMap((d) => d.files));
    await db.rpc('mark_files_purged', { p_ids: due.map((d) => d.cmr_id) });
  }
  const res = await db.rpc('purge_old_data', {});
  return { files: due.length, ...res };
}

// ---------- Tid -----------------------------------------------------------

export function localClock(date, tz = TZ) {
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-GB', {
    timeZone: tz, weekday: 'short', hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
  }).formatToParts(date).map((x) => [x.type, x.value]));
  return { weekday: p.weekday, hour: Number(p.hour), minute: Number(p.minute) };
}

export async function runSchedule(env, date) {
  const t = localClock(date);
  const out = {};
  const weekday = !['Sat', 'Sun'].includes(t.weekday);
  out.cmr = env.MAIL_MODE === 'hold' ? await sendPilotTestCmr(env) : await sendPendingCmr(env, 5);
  if (env.MAIL_MODE !== 'hold' && weekday && t.hour === 7 && t.minute >= 30) {        // 07:30–07:59, højst én oversigt pr. disponent pr. dag
    out.digest = await supabase(env).rpc('queue_digest', { p_app_url: appUrl(env), p_tz: TZ });
  }
  if (!env.PILOT_GATEWAY_URL && weekday && t.hour >= 9 && t.hour <= 16 && t.minute === 5) {   // hver time 09:05–16:05: alarmer (højst én af hver pr. dag)
    out.alerts = await supabase(env).rpc('queue_alerts', { p_platform_email: env.ADMIN_EMAIL || null, p_tz: TZ });
  }
  if (!env.PILOT_GATEWAY_URL && t.hour === 3 && t.minute >= 15 && t.minute < 20) {   // 03:15–03:19
    out.purge = await purge(env);
  }
  out.outbox = await flushOutbox(env, 10);
  return out;
}

// ---------- Indgange ------------------------------------------------------

export default {
  async email(message, env, ctx) {
    let res;
    try {
      if (message.rawSize > MAX_INBOUND && env.PILOT_GATEWAY_URL) {
        if (env.FORWARD_TO) await message.forward(env.FORWARD_TO);
        return;
      }
      const raw = await new Response(message.raw).arrayBuffer();
      res = await ingestRaw(env, raw, { from: message.from, to: message.to });
    } catch (e) {
      res = { status: 'error', error: e.message };
    }
    console.log('Mail ind', {status:res.status,assigned:res.assign||null});

    if (res.status === 'rejected') {
      if(env.PILOT_GATEWAY_URL && env.FORWARD_TO){
        await message.forward(env.FORWARD_TO);
        return;
      }
      message.setReject('Afsender er ikke godkendt til CMR-appen');
      return;
    }
    if (['not_route', 'no_org', 'error'].includes(res.status) && env.FORWARD_TO) {
      await message.forward(env.FORWARD_TO);   // skal være en bekræftet modtager i Email Routing
      return;
    }
    if (res.status === 'ok') ctx.waitUntil(flushOutbox(env, 5).catch((e) => console.error(e.message)));
  },

  async scheduled(event, env, ctx) {
    const out = await runSchedule(env, new Date(event.scheduledTime));
    if (out.cmr.found || out.outbox.found || out.digest || out.alerts || out.purge) console.log('Cron', JSON.stringify(out));
  },

  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === '/health') {
      if (!url.searchParams.has('deep')) return new Response('ok');
      // Til overvågningstjenester: 503 hvis databasen ikke svarer, eller CMR'er har ventet over 30 minutter
      try {
        const h = await supabase(env).rpc('health', {});
        const ok = !(h.oldestPendingMinutes > 30);
        return Response.json({ ok, pendingCmr: h.pendingCmr, oldestPendingMinutes: h.oldestPendingMinutes, errors24h: h.errors24h },
                             { status: ok ? 200 : 503 });
      } catch (e) {
        return Response.json({ ok: false, error: 'database' }, { status: 503 });
      }
    }
    if (url.pathname === '/ingest' && request.method === 'POST') {
      if (!env.TEST_TOKEN || request.headers.get('x-test-token') !== env.TEST_TOKEN) return new Response('forbidden', { status: 403 });
      if (Number(request.headers.get('content-length')) > MAX_INBOUND) return new Response('too large',{status:413});
      const raw = await request.arrayBuffer();
      if(raw.byteLength>MAX_INBOUND)return new Response('too large',{status:413});
      const ingestEnv=env.PILOT_GATEWAY_URL?{...env, ALLOWED_SENDERS:env.ALLOWED_SENDERS+',dispo@test.dk'}:env;
      const res = await ingestRaw(ingestEnv, raw, { from: '', to: url.searchParams.get('to') || '' });
      if (res.status === 'ok') await flushOutbox(env, 5);
      return Response.json(res, { status: res.status === 'ok' ? 200 : 422 });
    }
    if (url.pathname === '/run' && request.method === 'POST') {
      if (!env.TEST_TOKEN || request.headers.get('x-test-token') !== env.TEST_TOKEN) return new Response('forbidden', { status: 403 });
      return Response.json(await runSchedule(env, new Date()));
    }
    return new Response('CMR-app worker', { status: 404 });
  },
};
