const RPC = '/rest/v1/rpc/';
const MAX = 10;
const TZ = 'Europe/Copenhagen';

function setup() {
  settings();
  GmailApp.getAliases();
  const jobs = ['ingestMail', 'sendCmr', 'dailyDigest'];
  ScriptApp.getProjectTriggers().forEach(trigger => {
    if (jobs.includes(trigger.getHandlerFunction())) ScriptApp.deleteTrigger(trigger);
  });
  jobs.forEach(job => ScriptApp.newTrigger(job).timeBased().everyMinutes(1).create());
}

function settings() {
  const values = PropertiesService.getScriptProperties().getProperties();
  for (const key of ['SUPABASE_URL', 'SUPABASE_SERVICE_KEY', 'APP_URL', 'ALLOWED_SENDERS', 'ADMIN_EMAIL']) {
    if (!values[key]) throw new Error('Script Property mangler: ' + key);
  }
  values.SUPABASE_URL = values.SUPABASE_URL.replace(/\/+$/, '');
  values.APP_URL = values.APP_URL.replace(/\/+$/, '') + '/';
  return values;
}

function request(c, path, method, data) {
  const headers = { apikey: c.SUPABASE_SERVICE_KEY };
  if (!c.SUPABASE_SERVICE_KEY.startsWith('sb_secret_')) {
    headers.Authorization = 'Bearer ' + c.SUPABASE_SERVICE_KEY;
  }
  const options = { method: method || 'get', headers, muteHttpExceptions: true };
  if (data !== undefined) {
    options.contentType = 'application/json';
    options.payload = JSON.stringify(data);
  }
  const response = UrlFetchApp.fetch(c.SUPABASE_URL + path, options);
  const status = response.getResponseCode();
  if (status < 200 || status >= 300) throw new Error('Supabase HTTP ' + status + ' (' + path.split('?')[0].replace(/^\/storage\/.*$/, '/storage/') + ')');
  return response;
}

function get(c, path) {
  return JSON.parse(request(c, path).getContentText() || 'null');
}

function rpc(c, name, data) {
  return JSON.parse(request(c, RPC + name, 'post', data).getContentText() || 'null');
}

function locked(job) {
  const lock = LockService.getScriptLock();
  if (!lock.tryLock(100)) return;
  try { job(settings()); } finally { lock.releaseLock(); }
}

function address(value) {
  const raw = String(value || '').trim();
  const bracket = raw.match(/<([^<>]+)>/);
  const email = (bracket ? bracket[1] : raw).trim().toLowerCase();
  return /^[^\s@,;<>]+@[^\s@,;<>]+\.[^\s@,;<>]+$/.test(email) ? email : '';
}

function firstAddress(value) {
  const first = String(value || '').match(/"[^"]*"\s*<[^>]+>|[^,;]+/);
  return address(first && first[0]);
}

function allowed(c, sender) {
  return sender && c.ALLOWED_SENDERS.toLowerCase().split(/[\s,;]+/).filter(Boolean).some(rule =>
    rule.startsWith('@') ? sender.slice(sender.lastIndexOf('@')) === rule : sender === rule);
}

function label(thread, name) {
  thread.addLabel(GmailApp.getUserLabelByName(name) || GmailApp.createLabel(name));
}

function alertAdmin(c, subject, body) {
  try { GmailApp.sendEmail(c.ADMIN_EMAIL, subject, body); }
  catch (error) { console.error(subject + ': ' + error.message); }
}

function ingestMail() {
  locked(c => {
    const threads = GmailApp.search('subject:"Driver Instruction Trip" is:unread newer_than:14d', 0, MAX);
    let handled = 0;
    for (const thread of threads) {
      for (const msg of thread.getMessages()) {
        if (handled >= MAX) return;
        if (!msg.isUnread() || !/Driver Instruction Trip/i.test(msg.getSubject()) ||
          Date.now() - msg.getDate().getTime() > 14 * 86400000) continue;
        handled++;
        const sender = address(msg.getFrom());
        if (!allowed(c, sender)) {
          label(thread, 'cmr-afvist');
          msg.markRead();
          continue;
        }
        let parsed;
        try {
          const subject = msg.getSubject();
          const body = msg.getPlainBody();
          parsed = parseDiver(subject, body);
          const trip = rpc(c, 'ingest_trip', {
            p: parsed, p_dispo_email: sender, p_hauler_email: firstAddress(msg.getTo()),
            p_subject: subject, p_body: body
          });
          if (trip.assign_status === 'unassigned' && !trip.asked_at) askDriver(c, sender, trip, parsed);
          if (parsed.warnings.length) alertAdmin(c, 'CMR: bemærkninger til tur ' + parsed.tripNo, parsed.warnings.join('\n'));
        } catch (error) {
          label(thread, 'cmr-fejl');
          alertAdmin(c, 'CMR: rutemail kunne ikke indlæses', 'Tur: ' + (parsed?.tripNo || 'ukendt') + '\n' + error.message);
        }
        msg.markRead();
      }
    }
  });
}

function askDriver(c, to, trip, parsed) {
  const drivers = get(c, '/rest/v1/drivers?active=eq.true&select=id,name&order=name');
  const stop = parsed.stops[0];
  const lines = [
    'Hvem kører tur ' + trip.trip_no + '?',
    'Køretøj: ' + parsed.vehicles.ids.join(' / '),
    stop ? 'Første stop: ' + [stop.name, stop.postal, stop.dateEstimated && stop.date ? 'ca. ' + stop.date : stop.date].filter(Boolean).join(' · ') : '',
    '',
    ...drivers.map(driver => driver.name + ': ' + c.APP_URL + 'assign.html?l=' + encodeURIComponent(trip.link_token) + '&d=' + encodeURIComponent(driver.id))
  ];
  if (!drivers.length) lines.push('Opret en aktiv chauffør på ' + c.APP_URL + 'dispo.html');
  GmailApp.sendEmail(to, lines[0], lines.join('\n'));
  if (drivers.length) request(c, '/rest/v1/trips?id=eq.' + encodeURIComponent(trip.trip_id),
    'patch', { asked_at: new Date().toISOString() });
}

function goodsText(goods) {
  if (!goods) return '';
  const count = [goods.qty, goods.unit].filter(value => value != null && value !== '').join(' ');
  return [count, goods.kg == null ? '' : goods.kg + ' kg'].filter(Boolean).join(' · ');
}

const REASONS = {
  r1: 'Ingen til stede', r2: 'Stillet ved porten', r3: 'Stillet ved døren', r4: 'Modtager ville ikke skrive under'
};

function cmrMessage(doc) {
  const shipment = doc.shipments;
  const trip = shipment.trips;
  const stop = shipment.stops || {};
  const driver = doc.drivers || {};
  const ref = shipment.loading_ref || [shipment.pickup_city, stop.city || shipment.dest].filter(Boolean).join(' → ');
  const nosig = doc.kind === 'nosig';
  const subject = [nosig ? 'UDEN UNDERSKRIFT – CMR' : 'CMR', 'Tur ' + trip.trip_no, ref, trip.truck].filter(Boolean).join(' – ');
  const rows = [
    'Tur (chartek): ' + trip.trip_no,
    shipment.loading_ref && 'Loading ref: ' + shipment.loading_ref,
    'Fra: ' + [shipment.pickup_name, shipment.pickup_city].filter(Boolean).join(', '),
    'Til: ' + [stop.name, stop.street, stop.postal || shipment.dest, stop.seq ? '(stop ' + stop.seq + ')' : ''].filter(Boolean).join(', '),
    'Gods: ' + goodsText(shipment.goods),
    'Leveret: ' + Utilities.formatDate(new Date(doc.delivered_at || doc.created_at), TZ, 'dd.MM.yyyy HH:mm'),
    'Chauffør: ' + [driver.name, driver.hauler_name].filter(Boolean).join(' · '),
    'Køretøj: ' + [trip.truck, trip.trailer].filter(Boolean).join(' / '),
    doc.reason && 'Årsag: ' + (REASONS[doc.reason] || doc.reason),
    doc.note && 'Bemærkning: ' + doc.note,
    doc.gps && 'GPS: ' + doc.gps,
    'Vedhæftet: ' + (nosig ? doc.files.length + ' JPEG' : '1 PDF' + (doc.page_count ? ' (' + doc.page_count + (doc.page_count === 1 ? ' side)' : ' sider)') : ''))
  ];
  return { subject, body: rows.filter(Boolean).join('\n') };
}

function sendCmr() {
  locked(c => {
    const properties = PropertiesService.getScriptProperties();
    const docs = get(c, '/rest/v1/cmr_docs?status=eq.pending&order=created_at&limit=10&select=*,drivers(name,hauler_name),shipments(*,stops(*),trips(trip_no,truck,trailer))');
    for (const doc of docs) {
      const receipt = 'cmr-sent-' + doc.id;
      if (!properties.getProperty(receipt)) {
        try {
          const attachments = doc.files.map((file, i) => {
            const path = file.split('/').map(encodeURIComponent).join('/');
            const ext = doc.kind === 'nosig' ? 'jpg' : 'pdf';
            return request(c, '/storage/v1/object/cmr/' + path).getBlob().setName('CMR-' + (i + 1) + '.' + ext);
          });
          const mail = cmrMessage(doc);
          GmailApp.sendEmail(doc.recipients.join(','), mail.subject, mail.body, { attachments, name: 'CMR-app (test)' });
        } catch (error) {
          rpc(c, 'mark_cmr_sent', { p_id: doc.id, p_ok: false, p_error: error.message.slice(0, 500) });
          continue;
        }
        properties.setProperty(receipt, '1');
      }
      rpc(c, 'mark_cmr_sent', { p_id: doc.id, p_ok: true });
      properties.deleteProperty(receipt);
    }
  });
}

function dailyDigest() {
  const now = new Date();
  const date = Utilities.formatDate(now, TZ, 'yyyy-MM-dd');
  const weekday = new Date(date + 'T12:00:00Z').getUTCDay();
  if (weekday === 0 || weekday === 6 || Utilities.formatDate(now, TZ, 'HH:mm') < '07:30') return;
  locked(c => {
    const properties = PropertiesService.getScriptProperties();
    const sent = JSON.parse(properties.getProperty('cmr-digest') || '{"date":"","recipients":[]}');
    if (sent.date !== date) { sent.date = date; sent.recipients = []; }
    if (sent.done === date) return;
    const groups = new Map();
    const rows = get(c, '/rest/v1/missing_cmr?days_late=gte.1&status=eq.missing&order=days_late.desc');
    for (const row of rows) {
      if (!address(row.dispo_email)) continue;
      if (!groups.has(row.dispo_email)) groups.set(row.dispo_email, []);
      groups.get(row.dispo_email).push([row.trip_no, row.stop_city, row.loading_ref || row.pickup_city,
        'Forsinket ' + row.days_late + (row.days_late === 1 ? ' dag' : ' dage')].filter(Boolean).join(' · '));
    }
    for (const [email, lines] of groups) {
      if (sent.recipients.includes(email)) continue;
      GmailApp.sendEmail(email, 'Mangler CMR · ' + date, lines.join('\n') + '\n\n' + c.APP_URL + 'dispo.html');
      sent.recipients.push(email);
      properties.setProperty('cmr-digest', JSON.stringify(sent));
    }
    sent.done = date;
    properties.setProperty('cmr-digest', JSON.stringify(sent));
  });
}
