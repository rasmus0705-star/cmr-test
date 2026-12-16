import json, subprocess, os, base64, time
HERE = os.path.dirname(os.path.abspath(__file__)); OUT = os.path.join(HERE, 'out'); os.makedirs(OUT, exist_ok=True)
from playwright.sync_api import sync_playwright
def sql(q): return subprocess.run(['psql','-At','-c',q],capture_output=True,text=True).stdout.strip()   # bruger PG*-miljøvariabler
def ok(c, m):
    print(('ok  ' if c else 'FEJL ') + m)
    if not c: raise SystemExit(1)
b64 = lambda d: base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip('=')
exp = int(time.time()) + 36000
jwt = b64({'alg':'HS256','typ':'JWT'}) + '.' + b64({'sub':'11111111-1111-1111-1111-111111111111','email':'dispo@test.dk','role':'authenticated','aud':'authenticated','exp':exp}) + '.sig'
session = {'access_token': jwt, 'token_type': 'bearer', 'expires_in': 36000, 'expires_at': exp, 'refresh_token': 'r',
           'user': {'id':'11111111-1111-1111-1111-111111111111','email':'dispo@test.dk','aud':'authenticated','role':'authenticated'}}
SUPA = open(os.path.join(HERE, 'node_modules/@supabase/supabase-js/dist/umd/supabase.js')).read()
with sync_playwright() as p:
    b = p.chromium.launch(); ctx = b.new_context(viewport={'width': 1360, 'height': 1000})
    ctx.route('https://cdn.jsdelivr.net/**', lambda r: r.fulfill(status=200, content_type='application/javascript', body=SUPA))
    pg = ctx.new_page(); errs = []; pg.on('pageerror', lambda e: errs.append(str(e)))
    answers = []
    pg.on('dialog', lambda d: d.accept(answers.pop(0) if answers and d.type == 'prompt' else (d.default_value if d.type == 'prompt' else None)))
    pg.goto('http://127.0.0.1:8080/dispo.html')
    pg.wait_for_selector('#lf'); pg.screenshot(path=OUT + '/s-login.png')
    ok(pg.is_visible('text=Send mig et login-link'), 'login vises uden session')
    pg.evaluate('s => localStorage.setItem("sb-127-auth-token", s)', json.dumps(session))
    pg.goto('http://127.0.0.1:8080/dispo.html#oversigt'); pg.reload()
    pg.wait_for_selector('h1:has-text("mangler CMR")')
    ok(pg.inner_text('#me') == 'Mette Lund', 'logget ind som Mette Lund')
    ok('Holm Spedition' in pg.inner_text('#org') and pg.is_visible('nav a[href="#indstillinger"]') and pg.is_visible('#orgsel'),
       'firmanavn, admin-menu og firmaskift vises')
    ok(pg.locator('.card.panel').count() == 2, '2 ture uden chauffør vises')
    pg.screenshot(path=OUT + '/s-overview.png', full_page=True)
    t1 = sql("select id from trips where trip_no='26I99990001'")
    pg.select_option(f'[data-assign="{t1}"]', '00000000-0000-0000-0000-00000000000b')
    pg.click(f'[data-assign-go="{t1}"]')
    pg.wait_for_function('document.querySelectorAll(".card.panel").length === 1')
    ok(sql(f"select assign_status||'|'||locked from trips where id='{t1}'") == 'manual|false', 'tildelt fra oversigten (ikke låst)')
    ok(sql("select count(*) from driver_ids where id_norm='E1111AA' and source='learned'") == '1', 'reg.nr. E1111AA lært')

    t2 = sql("select id from trips where trip_no='26I99990003'")
    pg.goto(f'http://127.0.0.1:8080/dispo.html#tur-{t2}')
    pg.wait_for_selector('h1:has-text("Tur 26I99990003")')
    pg.screenshot(path=OUT + '/s-trip.png', full_page=True)
    ok(pg.locator('.doc').count() == 2, '2 CMR-dokumenter vises')
    ok('altid kopi til arkiv@holm.dk' in pg.inner_text('#rcpt'), 'firmaets faste kopi-modtager vises på turen')
    # ret dato på stop 2
    stop2 = sql(f"select id from stops where trip_id='{t2}' and seq=2")
    pg.click(f'[data-date="{stop2}"]'); pg.fill('td input[type=date]', '2026-12-20'); pg.click('td button.btn.sm:has-text("Gem")')
    pg.wait_for_selector('#lock:has-text("Lås op")')
    ok(sql(f"select delivery_date||'|'||date_estimated from stops where id='{stop2}'") == '2026-12-20|false', 'dato rettet, turen låst')
    # luk en sending uden CMR
    ship = sql(f"select id from shipments where trip_id='{t2}' and ship_key='REF:4000011'")
    answers.append('Kvittering modtaget pr. mail')
    pg.select_option(f'[data-ship="{ship}"]', 'closed')
    pg.wait_for_function(f'!document.querySelector(\'[data-ship="{ship}"] option[value=closed]\')')
    ok(sql(f"select status from shipments where id='{ship}'") == 'closed', 'sending markeret leveret uden CMR')
    # flyt 2 sendinger til Ion
    tro = sql(f"select string_agg(id::text, ',' order by ship_key) from shipments where trip_id='{t2}' and ship_key in ('REF:TRO000003','PU:AFSENDER3>DK9550MARIAGER')").split(',')
    for c in pg.locator('.chg-s:not([disabled])').all():
        c.set_checked(c.get_attribute('value') in tro)
    pg.select_option('#chg-d', '00000000-0000-0000-0000-00000000000c'); pg.fill('#chg-r', 'Trækker defekt')
    pg.click('#chg-go'); pg.wait_for_selector('.badge.info:has-text("Ion Popescu")')
    ok(sql(f"select count(*) from shipments where driver_id='00000000-0000-0000-0000-00000000000c'") == '2', '2 sendinger flyttet til Ion')
    ok(sql("select count(*) from mail_outbox where kind='reassigned'") == '1', 'vognmanden får besked')
    # modtagere
    pg.click('#rcpt-edit'); pg.fill('#rcpt-t', 'dispo@test.dk\nkunde@firma.dk'); pg.click('#rcpt-save')
    pg.wait_for_selector('#rcpt:has-text("kunde@firma.dk")')
    ok(sql(f"select array_to_string(cmr_recipients, ',') from trips where id='{t2}'") == 'dispo@test.dk,kunde@firma.dk', 'modtagere gemt')
    # åbn dokument (signeret link) og send igen
    doc = pg.locator('[data-open]').first.get_attribute('data-open')
    with ctx.expect_page() as pop: pg.click(f'[data-open="{doc}"]')
    popup = pop.value; popup.wait_for_url('**/object/sign/cmr/**', timeout=10000)
    ok('/storage/v1/object/sign/cmr/' in popup.url, 'Åbn giver et signeret link: ' + popup.url.split('?')[0][-40:]); popup.close()
    answers.append('kunde@firma.dk')
    pg.click(f'[data-resend="{doc}"]'); pg.wait_for_timeout(800)
    ok(sql("select count(*) from cmr_docs where recipients = '{kunde@firma.dk}' and status='pending'") == '1', 'Send igen opretter ny afsendelse')
    pg.wait_for_selector('.log li'); pg.screenshot(path=OUT + '/s-trip2.png', full_page=True)
    ok(pg.locator('.log li').count() >= 6, 'loggen viser %d linjer' % pg.locator('.log li').count())

    # ture-liste
    pg.goto('http://127.0.0.1:8080/dispo.html#ture'); pg.wait_for_selector('#tl table')
    ok(pg.locator('#tl tr.click').count() == 3, '3 åbne ture')
    pg.fill('#tq', 'tro-000001'); pg.wait_for_function('document.querySelectorAll("#tl tr.click").length === 1')
    ok(True, 'søgning på loading ref finder 1 tur')
    # chauffører
    pg.goto('http://127.0.0.1:8080/dispo.html#chauffoerer'); pg.wait_for_selector('#f-name')
    pg.fill('#f-name', 'Georgi Ivanov'); pg.fill('#f-phone', '+359 88 123'); pg.fill('#f-hn', 'Vest Trans'); pg.select_option('#f-lang', 'bg')
    pg.fill('#f-truck', 'e 2222 bb'); pg.click('#f-save'); pg.wait_for_selector('h2:has-text("er oprettet")')
    ok(sql("select d.lang||'|'||i.id_norm from drivers d join driver_ids i on i.driver_id=d.id where d.name='Georgi Ivanov'") == 'bg|E2222BB', 'chauffør oprettet med reg.nr.')
    ok('?t=' in pg.inner_text('#form .mono'), 'link vises: ' + pg.inner_text('#form .mono'))
    pg.screenshot(path=OUT + '/s-drivers.png', full_page=True)
    gid = sql("select id from drivers where name='Georgi Ivanov'")
    pg.click(f'[data-edit="{gid}"]'); pg.fill('#f-newid', 'TR 5555'); pg.select_option('#f-kind', 'trailer'); pg.click('#f-addid')
    pg.wait_for_selector('.chip:has-text("TR5555")')
    ok(sql(f"select count(*) from driver_ids where driver_id='{gid}'") == '2', 'trailer tilføjet')
    old = sql(f"select token from drivers where id='{gid}'")
    pg.click(f'[data-newl="{gid}"]'); pg.wait_for_timeout(600)
    ok(sql(f"select token from drivers where id='{gid}'") != old, 'nyt link')
    pg.click(f'[data-deact="{gid}"]'); pg.wait_for_selector(f'[data-del="{gid}"]')
    pg.click(f'[data-del="{gid}"]'); pg.wait_for_timeout(600)
    ok(sql(f"select count(*) from drivers where id='{gid}'") == '0', 'deaktiveret og slettet')

    # indstillinger og brugere
    pg.goto('http://127.0.0.1:8080/dispo.html#indstillinger'); pg.wait_for_selector('#s-save')
    pg.fill('#s-allowed', 'dispo@test.dk\n@holm.dk'); pg.fill('#s-cc', 'arkiv@holm.dk\nbogholderi@holm.dk'); pg.fill('#s-file', '14')
    pg.uncheck('#s-confirm'); pg.click('#s-save'); pg.wait_for_timeout(800)
    ok(sql("select array_to_string(allowed_senders, ',')||'|'||array_to_string(cc_recipients, ',')||'|'||file_days||'|'||confirm_ingest from orgs where slug='holm'")
       == '@holm.dk,dispo@test.dk|arkiv@holm.dk,bogholderi@holm.dk|14|false', 'indstillinger gemt')
    pg.fill('#s-cc', 'ikke-en-mail'); pg.click('#s-save'); pg.wait_for_selector('#toast.err')
    ok('Ugyldig mail' in pg.inner_text('#toast'), 'ugyldig mail afvises i indstillinger')
    pg.goto('http://127.0.0.1:8080/dispo.html#oversigt'); pg.goto('http://127.0.0.1:8080/dispo.html#indstillinger'); pg.wait_for_selector('#m-add')
    pg.fill('#m-email', 'Medarb@Holm.dk'); pg.fill('#m-name', 'Medarbejder'); pg.click('#m-add')
    pg.wait_for_selector('text=medarb@holm.dk')
    ok(sql("select role from dispatchers where email='medarb@holm.dk'") == 'dispatcher', 'bruger tilføjet som disponent')
    pg.screenshot(path=OUT + '/s-settings.png', full_page=True)
    # forbrug
    pg.goto('http://127.0.0.1:8080/dispo.html#forbrug'); pg.wait_for_selector('#csv')
    ok(pg.locator('.card table tr').count() == 2 and '3' in pg.inner_text('.card table'), 'forbrug pr. måned vises')
    with pg.expect_download() as dl: pg.click('#csv')
    csvtxt = open(dl.value.path(), encoding='utf-8-sig').read()
    ok(csvtxt.startswith('maaned;ture;sendinger_med_cmr'), 'forbrug kan hentes som CSV')
    pg.screenshot(path=OUT + '/s-usage.png', full_page=True)
    # skift firma
    pg.select_option('#orgsel', '00000000-0000-0000-0000-0000000000f2'); pg.wait_for_selector('#org:has-text("Nord Spedition")')
    ok(not pg.is_visible('nav a[href="#indstillinger"]'), 'i Nord Spedition er Mette disponent (ingen admin-menu)')
    pg.goto('http://127.0.0.1:8080/dispo.html#ture'); pg.wait_for_selector('#tl .empty')
    ok(True, 'Nord Spedition ser ingen af Holms ture')
    pg.select_option('#orgsel', sql("select id from orgs where slug='holm'")); pg.wait_for_selector('#org:has-text("Holm Spedition")')
    ok(not errs, 'ingen JS-fejl ' + str(errs))

    # assign.html
    lt = sql("select link_token from trips where trip_no='26I99990009'")
    ap = ctx.new_page(); ap.on('pageerror', lambda e: errs.append(str(e)))
    ap.set_viewport_size({'width': 390, 'height': 844})
    ap.goto(f'http://127.0.0.1:8080/assign.html?l={lt}&d=00000000-0000-0000-0000-00000000000c')
    ap.wait_for_selector('input[name=d]:checked'); ap.screenshot(path=OUT + '/s-assign.png', full_page=True)
    ok(ap.inner_text('h1') == 'Hvem kører tur 26I99990009?', 'assign.html viser turen og forvalgt chauffør')
    ap.click('#go'); ap.wait_for_selector('.msg.ok')
    ok(sql("select d.name from trips t join drivers d on d.id=t.driver_id where t.trip_no='26I99990009'") == 'Ion Popescu', 'tildelt via link: ' + ap.inner_text('.msg.ok'))
    ap.goto('http://127.0.0.1:8080/assign.html?l=forkert'); ap.wait_for_selector('.msg.err')
    ok('ikke gyldigt' in ap.inner_text('.msg.err'), 'forkert link afvises pænt')
    # ikke-disponent
    jwt2 = b64({'alg':'HS256'}) + '.' + b64({'sub':'2','email':'fremmed@x.dk','role':'authenticated','exp':exp}) + '.s'
    s2 = dict(session, access_token=jwt2, user={'id':'2','email':'fremmed@x.dk'})
    np_ = b.new_context().new_page(); np_.route('https://cdn.jsdelivr.net/**', lambda r: r.fulfill(status=200, content_type='application/javascript', body=SUPA))
    np_.goto('http://127.0.0.1:8080/dispo.html'); np_.evaluate('s => localStorage.setItem("sb-127-auth-token", s)', json.dumps(s2)); np_.reload()
    np_.wait_for_selector('.warn'); ok('ikke oprettet som disponent' in np_.inner_text('.warn'), 'fremmed bruger afvises')
    ok(not errs, 'ingen JS-fejl ' + str(errs))
    b.close()
