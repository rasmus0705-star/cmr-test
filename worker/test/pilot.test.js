import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { test } from 'node:test';
import vm from 'node:vm';
import worker, { ingestRaw, runSchedule } from '../src/index.js';
import { sendMail } from '../src/mail.js';

test('pilot ingest reaches only the scoped gateway, and hold keeps both queues intact', async t => {
  const raw=await readFile(new URL('./fixtures/trip2-forwarded.eml',import.meta.url));
  const actions=[];
  t.mock.method(globalThis,'fetch',async (url,options)=>{
    assert.equal(url,'https://pilot.example/functions/v1/cmr-pilot-mail');
    assert.equal(options.headers['x-cmr-pilot-key'],'test-key');
    const data=JSON.parse(options.body);
    actions.push(data.action);
    assert.equal(data.args.p.tripNo,'26I99990003');
    return Response.json({trip_id:'synthetic',trip_no:data.args.p.tripNo,created:true,assign_status:'auto',shipments:6});
  });
  const env = {
    PILOT_GATEWAY_URL:'https://pilot.example/functions/v1/cmr-pilot-mail',PILOT_GATEWAY_TOKEN:'test-key',
    TEST_TOKEN:'http-test',ALLOWED_SENDERS:'tester@example.com',MAIL_MODE:'hold',
  };
  const makeRequest=token=>new Request('https://worker.example/ingest',{method:'POST',headers:{'x-test-token':token},body:raw});
  assert.equal((await worker.fetch(makeRequest('wrong'),env)).status,403);
  const response=await worker.fetch(makeRequest('http-test'),env);
  assert.equal(response.status,200);
  assert.equal((await response.json()).tripNo,'26I99990003');
  await runSchedule(env,new Date('2026-12-14T06:35:00Z'));
  assert.deepEqual(actions,['ingest_trip']);
});

test('scoped gateway rejects anonymous and unsupported operations before contacting Supabase', async () => {
  const source=await readFile(new URL('../../supabase/functions/cmr-pilot-mail/index.ts',import.meta.url),'utf8');
  const secret='1'.repeat(64), calls=[];
  let handler;
  vm.runInNewContext(source,{
    Deno:{env:{get:key=>({CMR_PILOT_GATEWAY_TOKEN:secret,SUPABASE_URL:'https://db.example',
      SUPABASE_SERVICE_ROLE_KEY:'server-test-key'})[key]},serve:f=>{handler=f}},
    Request,Response,URL,AbortSignal,TextEncoder,crypto,console,
    fetch:async (url,options)=>{
      calls.push({url:url.href,body:JSON.parse(options.body)});
      return Response.json({ok:true});
    },
  });
  const request=(key,action,args={})=>new Request('https://edge.example',{
    method:'POST',headers:{'x-cmr-pilot-key':key},body:JSON.stringify({action,args}),
  });
  assert.equal((await handler(request('2'.repeat(64),'ingest_trip'))).status,403);
  assert.equal((await handler(request(secret,'removeFiles'))).status,400);
  assert.equal((await handler(request(secret,'sign_pending_files',{paths:['other-bucket/a.pdf']}))).status,400);
  assert.equal(calls.length,0);
  assert.equal((await handler(request(secret,'ingest_trip'))).status,200);
  assert.deepEqual(calls,[{url:'https://db.example/rest/v1/rpc/cmr_pilot_worker_rpc',body:{p_action:'ingest_trip',p_args:{}}}]);
});

test('Cloudflare pilot includes PDF bytes and sends only to the configured test recipient', async t => {
  const bytes=new TextEncoder().encode('%PDF-1.4 fixture');
  t.mock.method(globalThis,'fetch',async (url,options)=>{
    assert.equal(url,'https://pilot.example/signed-file');
    assert.equal(options.redirect,'manual');
    return new Response(bytes);
  });
  let message;
  await sendMail({
    MAIL_MODE:'cloudflare',PILOT_EMAIL:{send:async m=>{message=m;return {messageId:'synthetic'}}},
    PILOT_MAIL_TO:'verified@example.com',MAIL_FROM:'sender@example.com',
  },{
    to:['customer@example.com'],subject:'CMR',text:'Fiktiv CMR',
    attachments:[{url:'https://pilot.example/signed-file',name:'test.pdf'}],
  });
  assert.equal(message.to,'verified@example.com');
  assert.equal(message.attachments[0].type,'application/pdf');
  assert.deepEqual(new Uint8Array(message.attachments[0].content),bytes);
});

test('pilot Email Routing trusts only the first Cloudflare authentication field', async () => {
  const env = { PILOT_GATEWAY_URL: 'https://pilot.example', ALLOWED_SENDERS: 'dispo@test.dk' };
  const envelope = { from: 'dispo@test.dk', to: 'cmr@pilot.example' };
  const passing = 'Authentication-Results: mx.cloudflare.net; dmarc=pass header.from=test.dk';
  const failing = 'Authentication-Results: mx.cloudflare.net; dmarc=fail header.from=test.dk';
  const other = 'Authentication-Results: mx.example.net; dmarc=pass header.from=test.dk';
  const plain = 'From: dispo@test.dk\r\nSubject: test\r\n\r\nA plain message';
  const check = (...lines) => ingestRaw(env, new TextEncoder().encode([...lines, plain].join('\r\n')), envelope);

  assert.equal((await check()).reason, 'dmarc');
  assert.equal((await check(other, passing)).reason, 'dmarc');
  assert.equal((await check(failing, passing)).reason, 'dmarc');
  assert.equal((await check(passing, failing)).status, 'not_route');
});
test('pilot schedule claims and sends only the selected CMRs while the other queues stay held', async t => {
  const recipient = 'verified@example.com';
  const selected = {
    id:'selected',kind:'cmr',trip:{no:'test-trip',dispo_email:recipient},shipment:{loading_ref:'test-ref'},
    stop:{city:'Randers'},recipients:[recipient],files:['private/one.pdf'],created_at:'2026-12-15T12:00:00Z',
  };
  const unrelated = {...selected,id:'unrelated',shipment:{loading_ref:'other-ref'}};
  const redirected = {...selected,id:'redirected',shipment:{loading_ref:'redirected-ref'},recipients:['other@example.com']};
  const second = {...selected,id:'second',kind:'nosig',reason:'closed',shipment:{loading_ref:'second-ref'},files:['private/two.pdf']};
  const calls = [];
  const claims = new Set();
  t.mock.method(globalThis,'fetch',async (url,options)=>{
    if(url==='https://pilot.example/one.pdf'||url==='https://pilot.example/two.pdf') return new Response('%PDF-test');
    const {action,args}=JSON.parse(options.body);
    calls.push(action);
    switch(action){
    case 'pending_cmr': return Response.json([unrelated,selected,second,redirected]);
    case 'sign_pending_files':
      assert.ok([selected.files[0],second.files[0]].includes(args.paths[0]));
      return Response.json(['https://pilot.example/'+args.paths[0].split('/').pop()]);
    case 'claim_test_cmr': {
      const expected = args.ref==='test-ref'?selected:second;
      assert.deepEqual(args,{p_id:expected.id,trip:'test-trip',ref:expected.shipment.loading_ref,recipient});
      const acquired=!claims.has(args.ref);
      claims.add(args.ref);
      return Response.json(acquired);
    }
    case 'mark_cmr_sent':
      assert.ok([selected.id,second.id].includes(args.p_id));
      assert.equal(args.p_ok,true);
      return Response.json(null);
    default: throw Error('Unexpected separate queue operation: '+action);
    }
  });
  const messages = [];
  const env = {
    MAIL_MODE:'hold',PILOT_GATEWAY_URL:'https://pilot.example/gateway',PILOT_GATEWAY_TOKEN:'test',
    PILOT_ONE_SHOT_TRIP:'test-trip',PILOT_ONE_SHOT_REF:'test-ref,second-ref,redirected-ref',
    ALLOWED_SENDERS:'other@example.com, '+recipient,PILOT_MAIL_TO:'old-fixed@example.com',
    MAIL_FROM:'sender@example.com',PILOT_EMAIL:{send:async message=>{messages.push(message)}},
  };
  const tick = ()=>runSchedule(env,new Date('2026-12-15T06:35:00Z'));
  const runs=await Promise.all([tick(),tick()]);
  assert.equal(runs.reduce((total,run)=>total+run.cmr.sent,0),2);
  assert.equal(messages.length,2);
  assert.ok(messages.every(message=>message.to===recipient&&message.attachments.length===1));
  assert.ok(messages.some(message=>message.subject.includes('UDEN UNDERSKRIFT')&&message.text.includes('Lukket')));
  assert.equal(calls.filter(action=>action==='mark_cmr_sent').length,2);
});
