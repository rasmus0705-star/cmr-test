// Lille klient til Supabase REST + Storage med service-nøglen (kun på serveren, aldrig i repoet).
// Virker med både ny nøgle (sb_secret_…) og gammel service_role-JWT (eyJ…).

export function supabase(env) {
  const base = String(env.SUPABASE_URL || '').replace(/\/$/, '');
  const key = env.SUPABASE_SERVICE_KEY;
  if (!base || !key) throw new Error('SUPABASE_URL eller SUPABASE_SERVICE_KEY mangler');
  const headers = { apikey: key, 'content-type': 'application/json' };
  if (key.startsWith('eyJ')) headers.authorization = 'Bearer ' + key;

  async function req(path, opt = {}) {
    const res = await fetch(base + path, { ...opt, headers: { ...headers, ...(opt.headers || {}) } });
    const text = await res.text();
    if (!res.ok) throw new Error(`Supabase ${res.status} ${path.split('?')[0]}: ${text.slice(0, 300)}`);
    return text ? JSON.parse(text) : null;
  }

  return {
    rpc: (fn, args = {}) => req('/rest/v1/rpc/' + fn, { method: 'POST', body: JSON.stringify(args) }),
    select: (pathAndQuery) => req('/rest/v1/' + pathAndQuery),
    insert: (table, rows) =>
      req('/rest/v1/' + table, { method: 'POST', headers: { prefer: 'return=minimal' }, body: JSON.stringify(rows) }),

    // Signerede links til filer i bucket "cmr" (Brevo henter vedhæftningerne selv)
    async signedUrls(paths, expiresIn = 86400) {
      const out = await req('/storage/v1/object/sign/cmr', { method: 'POST', body: JSON.stringify({ expiresIn, paths }) });
      return paths.map((p) => {
        const hit = (out || []).find((x) => x.path === p) || {};
        if (!hit.signedURL) throw new Error('Fil findes ikke i storage: ' + p);
        return base + '/storage/v1' + hit.signedURL;
      });
    },

    removeFiles: (paths) =>
      req('/storage/v1/object/cmr', { method: 'DELETE', body: JSON.stringify({ prefixes: paths }) }),
  };
}
