const actions = new Set([
  'ingest_trip', 'queue_who_drives', 'driver_name', 'ingest_confirmation',
  'org_for_inbound', 'health', 'pending_cmr', 'claim_test_cmr', 'mark_cmr_sent', 'pending_mail', 'mark_mail_sent', 'queue_digest',
]);

const encoder = new TextEncoder();
const json = (data, status = 200) =>
  Response.json(data, { status, headers: { 'cache-control': 'no-store' } });

async function authorized(request) {
  const expected = Deno.env.get('CMR_PILOT_GATEWAY_TOKEN');
  const actual = request.headers.get('x-cmr-pilot-key');
  if (!expected || expected.length < 48 || !actual || actual.length !== expected.length) return false;
  const [a,b] = await Promise.all([expected,actual].map(async value =>
    new Uint8Array(await crypto.subtle.digest('SHA-256',encoder.encode(value)))));
  let difference=0;
  for(let i=0;i<a.length;i++) difference|=a[i]^b[i];
  return difference===0;
}

Deno.serve(async request => {
  if(request.method!=='POST') return json({error:'Method not allowed'},405);
  if(!await authorized(request)) return json({error:'Forbidden'},403);
  const base = Deno.env.get('SUPABASE_URL');
  const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if(!base||!service) return json({error:'Pilot backend unavailable'},503);

  async function backend(path, data) {
    const response = await fetch(new URL(path,base), {
      method:'POST',
      headers:{apikey:service,authorization:'Bearer '+service,'content-type':'application/json'},
      body:JSON.stringify(data),
      signal:AbortSignal.timeout(12000),
    });
    if(!response.ok) throw new Error('Pilot backend HTTP '+response.status);
    const text=await response.text();
    return text?JSON.parse(text):null;
  }
  const rpc=(action,args)=>backend('/rest/v1/rpc/cmr_pilot_worker_rpc',{p_action:action,p_args:args});

  try {
    const raw=await request.text();
    if(raw.length>1024*1024) return json({error:'Pilot payload too large'},413);
    const {action,args}=JSON.parse(raw);
    if(!args||typeof args!=='object'||Array.isArray(args)) return json({error:'Invalid arguments'},400);
    if(actions.has(action)) return json(await rpc(action,args));
    if(action!=='sign_pending_files') return json({error:'Unsupported pilot operation'},400);

    const paths=args.paths;
    if(!Array.isArray(paths)||!paths.length||paths.length>20||
        paths.some(path=>typeof path!=='string'||!/^[a-zA-Z0-9_-]+\/[a-f0-9-]{36}\/[a-f0-9-]+\.(pdf|jpg)$/.test(path))){
      return json({error:'Invalid attachment path'},400);
    }
    const allowed=await rpc('signable_files',{paths});
    if(!Array.isArray(allowed)||paths.some(path=>!allowed.includes(path)))return json({error:'Attachment unavailable'},404);
    const items=await backend('/storage/v1/object/sign/cmr-pilot',{paths,expiresIn:120});
    const result=paths.map(path=>{
      const signed=items.find(item=>item.path===path)?.signedURL;
      if(typeof signed!=='string'||!/^\/(storage\/v1\/)?object\/sign\/cmr-pilot\//.test(signed)){
        throw Error('Attachment signature unavailable');
      }
      return new URL(signed.startsWith('/storage/v1/')?signed:'/storage/v1'+signed,base).href;
    });
    return json(result);
  } catch(error) {
    if(error instanceof SyntaxError) return json({error:'Invalid JSON'},400);
    console.error('CMR pilot backend operation failed');
    return json({error:'CMR pilot backend operation failed'},502);
  }
});
