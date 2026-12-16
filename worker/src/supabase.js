// Lille klient til Supabase REST + Storage med service-nøglen (kun på serveren, aldrig i repoet).
// Virker med både ny nøgle (sb_secret_…) og gammel service_role-JWT (eyJ…).

export function supabase(env) {
  if (env.PILOT_GATEWAY_URL) return pilotGateway(env);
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
    driverName: async id => (await req('/rest/v1/drivers?select=name&id=eq.' + encodeURIComponent(id)))[0]?.name,
    enqueueIngestConfirmation: ({to,subject,body}, orgId) =>
      req('/rest/v1/mail_outbox', { method:'POST', headers:{prefer:'return=minimal'},
        body:JSON.stringify([{org_id:orgId,kind:'ingest_ok',to_emails:[to],subject,body}]) }),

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


function pilotGateway(env) {
  if (!env.PILOT_GATEWAY_TOKEN) throw new Error('Pilot gateway token is missing');
  async function rpc(action,args={}) {
    const response=await fetch(env.PILOT_GATEWAY_URL,{
      method:'POST',
      headers:{'content-type':'application/json','x-cmr-pilot-key':env.PILOT_GATEWAY_TOKEN},
      body:JSON.stringify({action,args}),
      signal:AbortSignal.timeout(20000),
    });
    if(!response.ok) throw new Error('Pilot gateway HTTP '+response.status);
    return response.json();
  }
  return {
    rpc,
    driverName:id=>rpc('driver_name',{id}),
    enqueueIngestConfirmation:(message,orgId)=>rpc('ingest_confirmation',{...message,org_id:orgId}),
    signedUrls:paths=>rpc('sign_pending_files',{paths}),
  };
}
