// Udgående mail via Brevo (gratis 300/dag, EU, databehandleraftale i vilkårene).
// MAIL_MODE=log skriver kun mails til loggen (brug det, før Brevo er sat op).

export async function sendMail(env, { to, subject, text, replyTo, attachments, fromName }) {
  const recipients = [...new Set((to || []).map((e) => String(e).trim().toLowerCase()).filter(Boolean))];
  if (!recipients.length) throw new Error('Ingen modtagere');

  if ((env.MAIL_MODE || 'brevo') === 'log') {
    console.log('MAIL (log)', JSON.stringify({ to: recipients, fromName, subject, replyTo, attachments: (attachments || []).map((a) => a.name) }));
    console.log(text);
    return { mode: 'log' };
  }
  if (env.MAIL_MODE === 'cloudflare') {
    if (!env.PILOT_EMAIL || !env.PILOT_MAIL_TO || !env.MAIL_FROM) throw new Error('Cloudflare pilot mail is not configured');
    const files = [];
    let total = 0;
    for (const attachment of attachments || []) {
      const response = await fetch(attachment.url, {signal:AbortSignal.timeout(10000),redirect:'manual'});
      if(!response.ok) throw new Error('CMR attachment unavailable');
      const content = await response.arrayBuffer();
      total += content.byteLength;
      if(total > 17 * 1024 * 1024) throw new Error('CMR attachments exceed the pilot mail size limit');
      files.push({content,filename:attachment.name,
        type:attachment.name.toLowerCase().endsWith('.pdf')?'application/pdf':'image/jpeg',disposition:'attachment'});
    }
    return env.PILOT_EMAIL.send({
      from:{email:env.MAIL_FROM,name:env.MAIL_FROM_NAME||'CMR-appen'},
      to:env.PILOT_MAIL_TO,subject:'[CMR pilot] '+subject,text,attachments:files,
    });
  }
  if (!env.BREVO_API_KEY || !env.MAIL_FROM) throw new Error('BREVO_API_KEY eller MAIL_FROM mangler');

  const body = {
    sender: { email: env.MAIL_FROM, name: fromName || env.MAIL_FROM_NAME || 'CMR-appen' },
    to: recipients.map((email) => ({ email })),
    subject,
    textContent: text,
    htmlContent: textToHtml(text),
  };
  if (replyTo) body.replyTo = { email: replyTo };
  if (attachments && attachments.length) body.attachment = attachments; // [{ url, name }]

  const res = await fetch(env.BREVO_API_URL || 'https://api.brevo.com/v3/smtp/email', {
    method: 'POST',
    headers: { 'api-key': env.BREVO_API_KEY, 'content-type': 'application/json', accept: 'application/json' },
    body: JSON.stringify(body),
  });
  if (!res.ok) throw new Error(`Brevo ${res.status}: ${(await res.text()).slice(0, 300)}`);
  return res.json().catch(() => ({}));
}

const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

// Ren tekst → enkel HTML med klikbare links
export function textToHtml(text) {
  const body = esc(text || '')
    .replace(/https?:\/\/[^\s<]+/g, (u) => `<a href="${u}">${u.length > 70 ? u.slice(0, 67) + '…' : u}</a>`)
    .replace(/\n/g, '<br>');
  return `<!doctype html><html><body style="font-family:Arial,Helvetica,sans-serif;font-size:14px;line-height:1.45;color:#14110f">${body}</body></html>`;
}

// Bruges kun hvis en rutemail mangler tekstdel
export function htmlToText(html) {
  return String(html || '')
    .replace(/<(style|script|head)[\s\S]*?<\/\1>/gi, '')
    .replace(/<br\s*\/?>/gi, '\n')
    .replace(/<\/(p|div|tr|li|h\d|table)>/gi, '\n')
    .replace(/<\/t[dh]>/gi, '\t')
    .replace(/<[^>]+>/g, '')
    .replace(/&nbsp;/gi, ' ').replace(/&amp;/gi, '&').replace(/&lt;/gi, '<').replace(/&gt;/gi, '>')
    .replace(/&quot;/gi, '"').replace(/&#(\d+);/g, (_, n) => String.fromCharCode(+n))
    .replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
}

const dk = (d) => {
  if (!d) return '';
  const [y, m, day] = String(d).slice(0, 10).split('-');
  return `${day}.${m}.${y}`;
};
const dkTime = (iso, tz = 'Europe/Copenhagen') =>
  new Intl.DateTimeFormat('da-DK', { timeZone: tz, day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit' })
    .format(new Date(iso));
const ascii = (s) => String(s || '').normalize('NFKD').replace(/[^\x20-\x7e]/g, '').replace(/[^A-Za-z0-9._-]+/g, '-').replace(/^-+|-+$/g, '');

const REASONS = {
  refused: 'Modtager ville ikke skrive under',
  closed: 'Lukket / ingen til stede',
  drop: 'Aftalt aflæsning uden kvittering',
  other: 'Andet',
};

// Bygger mailen for én indsendt CMR (data fra rpc pending_cmr)
export function buildCmrMail(c, signedUrls) {
  const t = c.trip || {}, st = c.stop || {}, sh = c.shipment || {}, dr = c.driver || {}, g = sh.goods || {};
  const nosig = c.kind === 'nosig';
  const ref = sh.loading_ref ? 'Ref ' + sh.loading_ref : (sh.pickup_city || '') + ' → ' + (st.city || sh.dest || '');
  const subject = `${nosig ? 'UDEN UNDERSKRIFT · ' : ''}CMR ${t.no} · ${ref} · ${st.city || ''}`.replace(/\s·\s$/, '');

  const goods = [g.qty && `${g.qty} ${g.unit || ''}`.trim(), g.kg && `${Number(g.kg).toLocaleString('da-DK')} kg`, g.ldm && `${g.ldm} ldm`, g.content]
    .filter(Boolean).join(' · ');
  let gps = '';
  if (c.gps) {
    const [lat, lng] = String(c.gps).split(',').map((x) => x.trim());
    if (lat && lng) gps = `https://maps.google.com/?q=${lat},${lng}`;
  }

  const lines = [
    nosig ? 'Gods leveret UDEN underskrift på CMR' : 'CMR for sending',
    '',
    `Tur: ${t.no}`,
    sh.loading_ref && `Loading ref: ${sh.loading_ref}`,
    `Stop ${st.seq ?? '?'}: ${[st.name, st.postal || st.city].filter(Boolean).join(', ')}${st.date ? ` (levering ${dk(st.date)})` : ''}`,
    (sh.pickup_name || sh.pickup_city) && `Afsender: ${[sh.pickup_name, sh.pickup_city].filter(Boolean).join(', ')}`,
    goods && `Gods: ${goods}`,
    `Chauffør: ${dr.name || '?'}${dr.hauler ? ` (${dr.hauler})` : ''}`,
    `Bil: ${[t.truck, t.trailer].filter(Boolean).join(' / ') || '?'}`,
    `Indsendt: ${dkTime(c.created_at)}`,
    nosig && `Årsag: ${REASONS[c.reason] || c.reason || '?'}`,
    c.note && `Note fra chauffør: ${c.note}`,
    gps && `Position: ${gps}`,
    '',
    `Vedhæftet: ${c.files.length} fil${c.files.length === 1 ? '' : 'er'}`,
    '',
    '— Sendt automatisk fra CMR-appen',
  ].filter((l) => typeof l === 'string');

  const base = ascii(`${nosig ? 'NOSIG' : 'CMR'}_${t.no}_${sh.loading_ref || 'stop' + (st.seq ?? '')}`);
  const attachments = c.files.map((path, i) => {
    const ext = (path.split('.').pop() || 'pdf').toLowerCase().replace(/[^a-z0-9]/g, '') || 'pdf';
    return { url: signedUrls[i], name: `${base}${c.files.length > 1 ? '_' + (i + 1) : ''}.${ext}` };
  });

  const org = c.org || {};
  return { to: c.recipients, subject, text: lines.join('\n').replace(/\n{3,}/g, '\n\n'), attachments,
           replyTo: t.dispo_email || org.reply_to || undefined,
           fromName: org.from_name || (org.name ? `CMR · ${org.name}` : undefined) };
}
