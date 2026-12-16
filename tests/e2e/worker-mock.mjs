// Mini-PostgREST + Storage + Brevo-mock til ende-til-ende-test af Workeren.
// RPC'er kører rigtigt mod lokal Postgres som rollen service_role.
import http from 'node:http';
import pg from 'pg';

const pool = new pg.Pool(); // PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE
const calls = [];
const argInfo = {};

async function fnArgs(fn) {
  if (argInfo[fn]) return argInfo[fn];
  const r = await pool.query(
    `select p.proargnames as names, array(select format_type(t, null) from unnest(p.proargtypes) t) as types, p.proretset as setof
       from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = $1`, [fn]);
  if (!r.rows.length) throw new Error('no function ' + fn);
  return (argInfo[fn] = r.rows[0]);
}

async function rpc(fn, args) {
  const info = await fnArgs(fn);
  const parts = [], vals = [];
  for (const [k, v] of Object.entries(args)) {
    const i = info.names.indexOf(k);
    if (i < 0) throw new Error(`arg ${k} not in ${fn}`);
    const type = info.types[i];
    vals.push(type === 'jsonb' ? JSON.stringify(v) : v);
    parts.push(`${k} => $${vals.length}::${type}`);
  }
  const call = `${fn}(${parts.join(', ')})`;
  const sql = info.setof ? `select coalesce(jsonb_agg(t), '[]'::jsonb) as r from ${call} t` : `select to_jsonb(${call}) as r`;
  const c = await pool.connect();
  try {
    await c.query('begin; set local role service_role');
    const r = await c.query(sql, vals);
    await c.query('commit');
    return r.rows[0].r;
  } catch (e) { await c.query('rollback'); throw e; } finally { c.release(); }
}

function send(res, code, body) {
  res.writeHead(code, { 'content-type': 'application/json' });
  res.end(body === undefined ? '' : JSON.stringify(body));
}

http.createServer(async (req, res) => {
  let body = '';
  for await (const ch of req) body += ch;
  const url = new URL(req.url, 'http://x');
  const json = body ? JSON.parse(body) : null;
  calls.push({ method: req.method, path: url.pathname, query: url.search, body: json, apikey: req.headers.apikey, auth: req.headers.authorization || null, brevoKey: req.headers['api-key'] || null });
  try {
    if (url.pathname === '/calls') return send(res, 200, calls.splice(0));
    if (!url.pathname.startsWith('/brevo') && req.headers.apikey !== 'sb_secret_test') return send(res, 401, { message: 'bad key' });
    let m;
    if ((m = url.pathname.match(/^\/rest\/v1\/rpc\/(\w+)$/))) {
      const r = await rpc(m[1], json || {});
      return r === null ? send(res, 204) : send(res, 200, r);
    }
    if (url.pathname === '/rest/v1/mail_outbox' && req.method === 'GET') {
      const lim = Number(url.searchParams.get('limit') || 10);
      const r = await pool.query(`select * from mail_outbox where status = 'pending' order by id limit $1`, [lim]);
      return send(res, 200, r.rows);
    }
    if (url.pathname === '/rest/v1/mail_outbox' && req.method === 'POST') {
      for (const row of [].concat(json)) await pool.query('insert into mail_outbox (org_id, kind, to_emails, subject, body) values ($1,$2,$3,$4,$5)', [row.org_id || null, row.kind, row.to_emails, row.subject, row.body]);
      return send(res, 201);
    }
    if (url.pathname === '/rest/v1/drivers' && req.method === 'GET') {
      const id = (url.searchParams.get('id') || '').replace(/^eq\./, '');
      const r = await pool.query('select name from drivers where id = $1', [id]);
      return send(res, 200, r.rows);
    }
    if (url.pathname === '/storage/v1/object/sign/cmr') {
      return send(res, 200, json.paths.map((p) => p.includes('missing') ? { error: 'Object not found', path: p, signedURL: null }
        : { error: null, path: p, signedURL: `/object/sign/cmr/${p}?token=t` }));
    }
    if (url.pathname === '/storage/v1/object/cmr' && req.method === 'DELETE') return send(res, 200, json.prefixes.map((name) => ({ name })));
    if (url.pathname === '/brevo') {
      if (req.headers['api-key'] !== 'brevo_test') return send(res, 401, { message: 'Key not found' });
      if (json.to.some((t) => t.email === 'fail@test.dk')) return send(res, 400, { message: 'invalid recipient' });
      return send(res, 201, { messageId: '<m' + calls.length + '@brevo>' });
    }
    send(res, 404, { message: 'not mocked ' + url.pathname });
  } catch (e) {
    send(res, 400, { message: e.message });
  }
}).listen(9999, () => console.log('worker-mock on 9999'));
