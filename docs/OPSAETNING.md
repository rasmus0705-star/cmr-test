# Opsætning (v1.2)

Rækkefølge: **Supabase → Brevo → Cloudflare Worker → Email Routing → GitHub Pages → firma og brugere → test**.
Brug kun fiktive data, indtil der er en databehandleraftale med speditøren.

Hemmeligheder (må **aldrig** i repoet):

| Hemmelighed | Hvor den skal ligge |
|---|---|
| Supabase secret key (`sb_secret_…` eller gammel `service_role`) | `wrangler secret put SUPABASE_SERVICE_KEY` |
| Brevo API-nøgle | `wrangler secret put BREVO_API_KEY` |
| Test-token til `/ingest` og `/run` (valgfri) | `wrangler secret put TEST_TOKEN` |
| Database-adgangskode (kun til `migrate.sh`) | Miljøvariabel på din egen maskine |

Offentligt (må gerne i repoet): Supabase-URL og **publishable**/anon-nøgle i `config.js`.

---

## 1. Supabase

### Ny installation
1. Opret projekt i en **EU-region** (fx Frankfurt).
2. Kør migreringerne i rækkefølge – vælg én måde:
   - **SQL Editor:** indsæt og kør hver fil i `supabase/migrations/` i navne-rækkefølge.
   - **Script:** `DATABASE_URL='postgresql://postgres:<kode>@db.<projekt>.supabase.co:5432/postgres' ./supabase/migrate.sh`
   - **Supabase CLI:** `supabase link` og `supabase db push`.
3. **Authentication → Sign In / Providers**: slå *Allow new users to sign up* fra (undtagen ved Microsoft-login, se afsnit 7).
4. **Authentication → URL Configuration**: Site URL og Redirect URL = `https://<bruger>.github.io/<repo>/dispo.html`.
5. **Project Settings → API Keys**: *Publishable key* til `config.js`, *Secret key* til Workeren.

### Opgradering fra v1.1 (allerede kørt `schema.sql` + `storage.sql`)
Kør kun `supabase/migrations/20261215000000_v1_2_orgs_usage.sql` i SQL Editor. Eller:
```bash
BASELINE=20261214000100 DATABASE_URL=… ./supabase/migrate.sh
```
Eksisterende data flyttes til firmaet `standard`, og eksisterende disponenter bliver administratorer.
Kør aldrig de gamle filer igen bagefter.

## 2. Firmaet

Ét firma pr. speditør. Ved opgradering findes `standard` allerede – giv det navn og adresse (SQL Editor):

```sql
update orgs set name = 'Testspeditør', slug = 'test', inbound_address = 'cmr-test@beersniffer.dk'
 where slug = 'standard';
```

Opret dispo-brugere: **Authentication → Users → Add user** (mail + adgangskode, *Auto Confirm User*), og knyt dem til firmaet:

```sql
insert into dispatchers (org_id, email, name, role)
select id, 'din@arbejdsmail.dk', 'Rasmus', 'admin' from orgs where slug = 'test';
```

Resten styrer firmaets administrator selv på dispo-siden under **Indstillinger**: godkendte afsendere, kopi-modtagere, afsendernavn, kvittering, daglig oversigt, alarmer, slettefrister og brugere.

Flere firmaer i samme installation: se `docs/NY-KUNDE.md`.

## 3. Brevo (udgående mail)

1. Opret konto (gratis: 300 mails pr. dag). Databehandleraftalen er en del af vilkårene.
2. **Senders, Domains & Dedicated IPs → Domains → Add domain**: `cmr.beersniffer.dk`.
3. Læg Brevos DNS-poster (brevo-code TXT, DKIM, DMARC) i **Cloudflare DNS**. Tryk *Verify*.
4. **Senders**: tilføj `cmr@cmr.beersniffer.dk`.
5. **SMTP & API → API Keys → Generate**: gem som Worker-hemmelighed.

Afsenderadressen er fælles. Afsendernavnet sættes pr. firma (fx "CMR · Holm Spedition"), og svar går til dispo.

## 4. Cloudflare Worker

```bash
cd worker
npm install
npm test
npx wrangler login
```

Ret `[vars]` i `wrangler.toml`:

| Variabel | Værdi |
|---|---|
| `SUPABASE_URL` | `https://<projekt>.supabase.co` |
| `APP_URL` | `https://<bruger>.github.io/<repo>/` (med `/` til sidst) |
| `INBOUND_ADDRESSES` | alle adresser, der sendes til Workeren, fx `cmr-test@beersniffer.dk` |
| `ALLOWED_SENDERS` | reserve for firmaer uden egne afsenderregler |
| `MAIL_MODE` | `log` i starten, derefter `brevo` |
| `MAIL_FROM` | `cmr@cmr.beersniffer.dk` |
| `ADMIN_EMAIL` | din mail: kopi af alle alarmer |
| `FORWARD_TO` | din Gmail (bekræftet modtager). Mails, der ikke er rutemails, eller som kommer til en ukendt adresse, sendes hertil |

```bash
npx wrangler secret put SUPABASE_SERVICE_KEY
npx wrangler secret put BREVO_API_KEY
npx wrangler secret put TEST_TOKEN          # valgfri
npx wrangler deploy
curl https://cmr-worker.<konto>.workers.dev/health?deep=1
```

Tidsplan: hvert minut sendes CMR'er og beskeder · 07:30 hverdage daglig oversigt · hver time 09–16 hverdage alarmer · 03:15 sletning efter hvert firmas frister.

**Overvågning udefra (anbefalet):** opret et gratis tjek hos en overvågningstjeneste (fx UptimeRobot) på `…/health?deep=1`. Den svarer 503, hvis databasen ikke svarer, eller hvis CMR'er har ventet over 30 minutter.

## 5. Email Routing → Worker

Dashboard: `beersniffer.dk` → Email → Email Routing → Routing rules → `cmr-test@beersniffer.dk` → *Send to a Worker* → `cmr-worker`.

API (`PUT /zones/{zone_id}/email/routing/rules/{rule_id}`):
```json
{ "name": "CMR-test til worker", "enabled": true,
  "matchers": [ { "type": "literal", "field": "to", "value": "cmr-test@beersniffer.dk" } ],
  "actions":  [ { "type": "worker", "value": ["cmr-worker"] } ] }
```

Hvert firma får sin egen adresse (fx `holm@ind.cmr-app.dk`). Tilføj en regel pr. adresse – eller en *catch-all* til Workeren – og sæt adressen i `orgs.inbound_address`.

## 6. GitHub Pages

Læg filerne fra `web/` i roden ved siden af PWA'en: `config.js`, `js/cmr-api.js`, `js/cmr-pdf.js`, `dispo.html`, `assign.html`. Kobl PWA'en til data som beskrevet i `docs/INTEGRATION.md`.

Eget domæne (fx `cmr.speditor.dk`): GitHub → Settings → Pages → Custom domain + én CNAME-post hos domænets ejer. Ret `APP_URL` i `config.js` og `wrangler.toml` og redirect-URL'en i Supabase.

## 7. Microsoft-login for dispo (valgfrit)

1. Firmaets IT opretter en app-registrering i Microsoft Entra ID (redirect-URI: `https://<projekt>.supabase.co/auth/v1/callback`) og giver dig klient-id og hemmelighed.
2. Supabase: **Authentication → Sign In / Providers → Azure**: indsæt dem, og sæt *Azure Tenant URL* til `https://login.microsoftonline.com/<tenant-id>`, så kun firmaets egne konti kan logge ind.
3. Slå *Allow new users to sign up* til. Det er sikkert, fordi kun mails i `dispatchers` ser data.
4. Sæt `MICROSOFT_LOGIN: true` i `config.js`.

## 8. Test trin for trin

1. `POST /ingest` med en test-mail (tilføj midlertidigt `dispo@test.dk` som godkendt afsender i Indstillinger):
   ```bash
   curl -X POST "https://cmr-worker.<konto>.workers.dev/ingest?to=cmr-test@beersniffer.dk" \
        -H "x-test-token: <TEST_TOKEN>" --data-binary @worker/test/fixtures/trip2.eml
   ```
2. Dispo-siden: log ind → Chauffører → opret dig selv med reg.nr. `BC11AAA`.
3. Send en fiktiv rutemail (emne `Driver Instruction Trip 26I99990003`, tekst fra `parser/fixtures/trip2.txt`) fra din arbejdsmail til `cmr-test@beersniffer.dk` → kvittering.
4. `MAIL_MODE = "brevo"` → deploy → chauffør-link på telefonen → scan → mail med PDF og kopi til firmaets kopi-modtagere.
5. Ukendt reg.nr. → "Hvem kører?" → klik → næste mail tildeles automatisk.
6. Override på dispo-siden: dato, flyt, luk uden CMR, modtagere, lås op.
7. Offline: flytilstand → scan → "Venter på net" → net til → mail.
8. Indstillinger: tilføj en bruger, ret slettefrister. Forbrug: tal for måneden og CSV.
9. Alarm: sæt "Alarm hvis ingen rutemails i" til 2 timer og vent – mail til administratorerne og `ADMIN_EMAIL`.

## 9. Kendte grænser

- Workers gratis-plan: 10 ms CPU pr. kald. Står der *Exceeded CPU Limit* i loggen, så skift til Workers Paid.
- Brevo gratis: 300 mails pr. dag. Supabases gratis-plan er til test – brug en betalt plan med backup, når rigtige kunder kommer på.
- Filer, der er uploadet, men aldrig indsendt (afbrudt midt i), slettes ikke automatisk endnu.
