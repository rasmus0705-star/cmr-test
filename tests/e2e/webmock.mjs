// Kun til test. Supabase-lignende testserver: PostgREST-RPC (rigtig Postgres, roller + JWT-claims), Storage og lidt Auth.
import http from 'node:http';
import pg from 'pg';

const pool = new pg.Pool(); // PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE
const files = new Map();
const log = [];
const argInfo = {};

async function fnInfo(fn) {
  if (argInfo[fn]) return argInfo[fn];
  const r = await pool.query(
    `select p.proargnames as names, array(select format_type(t, null) from unnest(p.proargtypes) t) as types, p.proretset as setof
       from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = $1`, [fn]);
  if (!r.rows.length) throw Object.assign(new Error('Could not find the function ' + fn), { status: 404 });
  return (argInfo[fn] = r.rows[0]);
}

function who(req) {
  const auth = String(req.headers.authorization || '').replace(/^Bearer\s+/i, '');
  const parts = auth.split('.');
  if (parts.length === 3) {
    const claims = JSON.parse(Buffer.from(parts[1], 'base64url').toString());
    return { role: claims.role || 'anon', claims };
  }
  if (!req.headers.apikey) throw Object.assign(new Error('No API key found in request'), { status: 401 });
  return { role: 'anon', claims: { role: 'anon' } };
}

async function asRole(w, sql, vals) {
  const c = await pool.connect();
  try {
    await c.query('begin');
    await c.query(`set local role ${w.role === 'authenticated' ? 'authenticated' : w.role === 'service_role' ? 'service_role' : 'anon'}`);
    await c.query(`select set_config('request.jwt.claims', $1, true)`, [JSON.stringify(w.claims)]);
    const r = await c.query(sql, vals);
    await c.query('commit');
    return r;
  } catch (e) { await c.query('rollback'); throw e; } finally { c.release(); }
}

async function rpc(w, fn, args) {
  const info = await fnInfo(fn);
  const parts = [], vals = [];
  for (const [k, v] of Object.entries(args || {})) {
    const i = info.names.indexOf(k);
    if (i < 0) throw Object.assign(new Error(`Could not find the function ${fn}(${Object.keys(args).join(', ')})`), { status: 404 });
    const type = info.types[i];
    vals.push(type === 'jsonb' ? JSON.stringify(v) : v);
    parts.push(`${k} => $${vals.length}::${type}`);
  }
  const call = `${fn}(${parts.join(', ')})`;
  const sql = info.setof ? `select coalesce(jsonb_agg(t), '[]'::jsonb) as r from ${call} t` : `select to_jsonb(${call}) as r`;
  return (await asRole(w, sql, vals)).rows[0].r;
}

function cors(req, res) {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET,POST,PATCH,PUT,DELETE,OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', req.headers['access-control-request-headers'] || 'authorization,apikey,content-type');
}
function send(res, code, body, type = 'application/json') {
  res.writeHead(code, { 'content-type': type });
  res.end(body === undefined ? '' : (Buffer.isBuffer(body) ? body : JSON.stringify(body)));
}

http.createServer(async (req, res) => {
  cors(req, res);
  if (req.method === 'OPTIONS') { res.writeHead(204); return res.end(); }
  const chunks = [];
  for await (const ch of req) chunks.push(ch);
  const raw = Buffer.concat(chunks);
  const url = new URL(req.url, 'http://x');
  const p = decodeURIComponent(url.pathname);
  log.push(req.method + ' ' + p);
  try {
    if (p === '/__log') return send(res, 200, log.splice(0));
    if (p === '/__files') return send(res, 200, [...files.keys()]);
    if (p.startsWith('/auth/v1/logout')) return send(res, 204);
    if (p === '/auth/v1/user') { const w = who(req); return send(res, 200, { id: w.claims.sub, email: w.claims.email, aud: 'authenticated', role: w.role }); }
    const w = who(req);
    let m;
    if ((m = p.match(/^\/rest\/v1\/rpc\/(\w+)$/))) {
      const r = await rpc(w, m[1], raw.length ? JSON.parse(raw) : {});
      return r === null ? send(res, 204) : send(res, 200, r);
    }
    if ((m = p.match(/^\/storage\/v1\/object\/cmr\/(.+)$/)) && req.method === 'POST') {
      const path = m[1];
      const ok = (await asRole(w, 'select public.valid_driver_token($1) as ok', [path.split('/')[0]])).rows[0].ok;
      if (!ok) return send(res, 400, { statusCode: '403', error: 'Unauthorized', message: 'new row violates row-level security policy' });
      if (files.has(path)) return send(res, 400, { statusCode: '409', error: 'Duplicate', message: 'The resource already exists' });
      await pool.query("insert into storage.objects(bucket_id,name) values ('cmr',$1)", [path]);
      files.set(path, { type: req.headers['content-type'], data: raw });
      return send(res, 200, { Key: 'cmr/' + path, Id: path });
    }
    if ((m = p.match(/^\/storage\/v1\/object\/sign\/cmr\/(.+)$/)) && req.method === 'POST') {
      const ok = (await asRole(w, 'select public.is_dispatcher() as ok', [])).rows[0].ok;
      if (!ok) return send(res, 400, { statusCode: '403', error: 'Unauthorized', message: 'not allowed' });
      if (!files.has(m[1])) return send(res, 400, { statusCode: '404', error: 'not_found', message: 'Object not found' });
      return send(res, 200, { signedURL: '/object/sign/cmr/' + m[1] + '?token=test' });
    }
    if ((m = p.match(/^\/storage\/v1\/object\/sign\/cmr\/(.+)$/)) && req.method === 'GET') {
      const f = files.get(m[1]);
      return f ? send(res, 200, f.data, f.type) : send(res, 404, { message: 'not found' });
    }
    send(res, 404, { message: 'not mocked ' + p });
  } catch (e) {
    send(res, e.status || 400, { code: e.code, message: e.message });
  }
}).listen(9998, () => console.log('webmock on 9998'));
