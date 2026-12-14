import json, subprocess, os
HERE = os.path.dirname(os.path.abspath(__file__)); OUT = os.path.join(HERE, 'out'); os.makedirs(OUT, exist_ok=True)
from playwright.sync_api import sync_playwright
def sql(q): return subprocess.run(['psql','-At','-c',q],capture_output=True,text=True).stdout.strip()   # bruger PG*-miljøvariabler
ok = lambda c, m: print(('ok  ' if c else 'FEJL ') + m) or (c or exit(1))
with sync_playwright() as p:
    b = p.chromium.launch(); ctx = b.new_context(); pg = ctx.new_page()
    errs = []; pg.on('pageerror', lambda e: errs.append(str(e)))
    pg.goto('http://127.0.0.1:8080/driver-test.html?t=tokenmarek&x=1')
    tok = pg.evaluate('CMR.init()')
    ok(tok == 'tokenmarek' and 't=' not in pg.url and 'x=1' in pg.url, 'token gemt og fjernet fra adressen: ' + pg.url)
    data = pg.evaluate('CMR.load()')
    ships = data['trips'][0]['shipments']
    ok(data['driver']['name'] == 'Marek Nowak' and len(ships) == 6 and data['trips'][0]['recipients'] == ['dispo@test.dk'], 'data hentet: 1 tur, 6 sendinger')
    s1, s2 = ships[0]['id'], ships[1]['id']
    # lav et JPEG-billede via canvas og en PDF
    make = '''async () => { const c = document.createElement('canvas'); c.width = 1240; c.height = 1754; const x = c.getContext('2d');
      x.fillStyle = '#fff'; x.fillRect(0,0,c.width,c.height); x.fillStyle = '#000'; x.font = '60px sans-serif'; x.fillText('CMR TEST', 100, 200);
      const jpg = await new Promise(r => c.toBlob(r, 'image/jpeg', .8)); return CMRPDF.fromImages([jpg, jpg], {title: 'CMR test'}); }'''
    pg.evaluate('async () => { window.pdf = await (' + make + ')(); window.events = []; ["queue","sent","failed"].forEach(e => CMR.on(e, d => events.push([e, d]))); }')
    ok(pg.evaluate('pdf.size') > 1000 and pg.evaluate('pdf.type') == 'application/pdf', 'PDF lavet i browseren (%d bytes)' % pg.evaluate('pdf.size'))
    pg.evaluate(f'CMR.submit({{shipmentId: "{s1}", kind: "cmr", files: [pdf], recipients: ["dispo@test.dk","kunde@firma.dk"]}})')
    pg.wait_for_function('events.some(e => e[0] === "sent")', timeout=10000)
    ok(sql(f"select status from shipments where id='{s1}'") == 'queued', 'sending 1 indsendt → status queued')
    files = json.loads(subprocess.run(['curl','-s','--noproxy','*','http://127.0.0.1:9998/__files'],capture_output=True,text=True).stdout)
    ok(any(f.startswith('tokenmarek/' + s1 + '/') and f.endswith('.pdf') for f in files), 'PDF uploadet til tokenmarek/<sending>/…pdf')
    # offline
    ctx.set_offline(True)
    pg.evaluate(f'CMR.submit({{shipmentId: "{s2}", kind: "nosig", files: [pdf], recipients: ["dispo@test.dk"], reason: "refused", note: "lukket", gps: "56.1,10.2,15"}})')
    pg.wait_for_timeout(800)
    q = pg.evaluate('CMR.pending()')
    ok(len(q) == 1 and q[0]['state'] == 'waiting', 'offline: 1 job venter i udbakken')
    off = pg.evaluate('CMR.load()')
    ok(off['offline'] is True and len(off['trips']) == 1, 'offline: data vises fra cache')
    ctx.set_offline(False); pg.route('http://127.0.0.1:9998/**', lambda r: r.abort('internetdisconnected'))
    pg.reload(); pg.evaluate('CMR.init()')            # appen genstartes, serveren kan stadig ikke nås
    pg.wait_for_timeout(500)
    ok(len(pg.evaluate('CMR.pending()')) == 1, 'udbakken overlever genstart')
    pg.unroute('http://127.0.0.1:9998/**')
    pg.evaluate('window.events = []; CMR.on("sent", d => events.push(["sent", d])); window.dispatchEvent(new Event("online"))')
    pg.wait_for_function('events.some(e => e[0] === "sent")', timeout=10000)
    ok(len(pg.evaluate('CMR.pending()')) == 0 and sql(f"select status from shipments where id='{s2}'") == 'queued', 'online igen → sendt automatisk')
    ok(sql(f"select kind||'|'||reason||'|'||gps from cmr_docs where shipment_id='{s2}'") == 'nosig|refused|56.1,10.2,15', 'uden underskrift: årsag og position gemt')
    # afvist af serveren (sending tilhører en anden chauffør)
    other = sql("select s.id from shipments s join trips t on t.id=s.trip_id where t.trip_no='26I99990001'")
    pg.evaluate('async () => { window.pdf = await (' + make + ')(); }')
    pg.evaluate(f'window.events=[]; CMR.on("failed", d => events.push(["failed", d])); CMR.submit({{shipmentId: "{other}", kind: "cmr", files: [pdf], recipients: ["dispo@test.dk"]}})')
    pg.wait_for_function('events.some(e => e[0] === "failed")', timeout=10000)
    q = pg.evaluate('CMR.pending()')
    ok(q[0]['state'] == 'failed' and 'tilhører' in q[0]['error'] or 'hører ikke' in q[0]['error'], 'serveren afviser → job markeret fejlet: ' + q[0]['error'])
    pg.evaluate(f'CMR.discard("{q[0]["id"]}")')
    ok(len(pg.evaluate('CMR.pending()')) == 0, 'fejlet job kan fjernes')
    # ugyldigt link
    pg.goto('http://127.0.0.1:8080/driver-test.html?t=forkert'); pg.evaluate('CMR.init()')
    r = pg.evaluate('CMR.load().then(() => "ok", e => e.invalidLink ? "invalid" : e.message)')
    ok(r == 'invalid' and pg.evaluate('CMR.token') is None, 'ugyldigt link opdages og glemmes')
    ok(sql("select count(*) from cmr_docs") == '2', 'kun 2 CMR i databasen (ingen dubletter)')
    ok(not errs, 'ingen JS-fejl ' + str(errs))
    b.close()
