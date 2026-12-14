# Opsætning af testmiljøet (v1.1)

Rækkefølge: **Supabase → Brevo → Cloudflare Worker → Email Routing → GitHub Pages → test**.
Brug kun fiktive data, indtil der er en databehandleraftale med speditøren.

Hemmeligheder (må **aldrig** i repoet):

| Hemmelighed | Hvor den skal ligge |
|---|---|
| Supabase secret key (`sb_secret_…` eller gammel `service_role`) | `wrangler secret put SUPABASE_SERVICE_KEY` |
| Brevo API-nøgle | `wrangler secret put BREVO_API_KEY` |
| Test-token til `/ingest` og `/run` (valgfri) | `wrangler secret put TEST_TOKEN` |

Offentligt (må gerne i repoet): Supabase-URL og **publishable**/anon-nøgle i `config.js`.

---

## 1. Supabase

1. Opret projekt i en **EU-region** (fx Frankfurt). Notér projekt-URL'en.
2. **SQL Editor** → kør hele `supabase/schema.sql` → kør `supabase/storage.sql`. Begge kan køres igen ved opdateringer.
3. **Authentication → Sign In / Providers**: slå *Allow new users to sign up* fra.
4. **Authentication → URL Configuration**: Site URL og Redirect URL = `https://<bruger>.github.io/<repo>/dispo.html`.
5. **Authentication → Users → Add user → Create new user**: dispo's mail + adgangskode, *Auto Confirm User* til.
6. Gør brugeren til disponent (SQL Editor):
   ```sql
   insert into dispatchers (email, name) values ('din@arbejdsmail.dk', 'Rasmus');
   ```
   Mailen skal være med små bogstaver.
7. **Project Settings → API Keys**: kopiér *Publishable key* til `config.js` og *Secret key* til Workeren (trin 3).

Login-link på mail (i stedet for adgangskode) virker kun til projektets egne medlemmer, indtil der er sat egen SMTP op: **Authentication → Emails → SMTP** med Brevo (`smtp-relay.brevo.com`, port 587, Brevo-SMTP-login og SMTP-nøgle).

## 2. Brevo (udgående mail)

1. Opret gratis konto (300 mails pr. dag). Databehandleraftalen er en del af vilkårene.
2. **Senders, Domains & Dedicated IPs → Domains → Add domain**: `cmr.beersniffer.dk` (et underdomæne, så det ikke rører Email Routing på `beersniffer.dk`).
3. Læg de DNS-poster, Brevo viser (brevo-code TXT, DKIM og DMARC), i **Cloudflare DNS** for `beersniffer.dk`. Tryk *Verify* i Brevo.
4. **Senders**: tilføj `cmr@cmr.beersniffer.dk`.
5. **SMTP & API → API Keys → Generate**: gem nøglen som Worker-hemmelighed.

## 3. Cloudflare Worker

```bash
cd worker
npm install
npm test                       # 8 test uden net
npx wrangler login
```

Ret `[vars]` i `wrangler.toml`:

| Variabel | Test-værdi |
|---|---|
| `SUPABASE_URL` | `https://<projekt>.supabase.co` |
| `APP_URL` | `https://<bruger>.github.io/<repo>/` (med `/` til sidst) |
| `INBOUND_ADDRESSES` | `cmr-test@beersniffer.dk` |
| `ALLOWED_SENDERS` | din arbejdsmail (kommasepareret; `@domæne.dk` godkender hele domænet) |
| `MAIL_MODE` | `log` i starten, derefter `brevo` |
| `MAIL_FROM` | `cmr@cmr.beersniffer.dk` |
| `FORWARD_TO` | din Gmail (skal være bekræftet modtager i Email Routing). Mails, der ikke er rutemails, sendes videre hertil |
| `ADMIN_EMAIL` | din mail (Reply-To på systembeskeder) |
| `CONFIRM_INGEST` | `1` = dispo får kvittering for hver rutemail |

```bash
npx wrangler secret put SUPABASE_SERVICE_KEY
npx wrangler secret put BREVO_API_KEY
npx wrangler secret put TEST_TOKEN          # valgfri
npx wrangler deploy
curl https://cmr-worker.<konto>.workers.dev/health      # → ok
```

Cron kører hvert minut (afsendelse), 07:30 på hverdage (daglig oversigt) og 03:15 (sletning efter fristerne). Logs: `npx wrangler tail` eller Cloudflare-dashboardet.

## 4. Email Routing → Worker

I dag sender reglen `cmr-test@beersniffer.dk` videre til Gmail. Den skal i stedet sende til Workeren:

**Dashboard**: `beersniffer.dk` → Email → Email Routing → Routing rules → `cmr-test@beersniffer.dk` → Edit → Action: *Send to a Worker* → `cmr-worker`.

**Eller API** (`PUT /zones/{zone_id}/email/routing/rules/{rule_id}`):
```json
{ "name": "CMR-test til worker", "enabled": true,
  "matchers": [ { "type": "literal", "field": "to", "value": "cmr-test@beersniffer.dk" } ],
  "actions":  [ { "type": "worker", "value": ["cmr-worker"] } ] }
```

Behold Gmail som bekræftet modtager – den bruges af `FORWARD_TO`.

## 5. GitHub Pages

Læg filerne fra `web/` i roden af Pages-sitet ved siden af PWA'en:

```
index.html, sw.js, manifest.webmanifest, ikoner   ← PWA v0.2 (Codex)
config.js                                          ← fra web/ (udfyld)
js/cmr-api.js, js/cmr-pdf.js                       ← fra web/
dispo.html, assign.html                            ← fra web/
```

Kobl PWA'en til data som beskrevet i `docs/INTEGRATION.md`.

## 6. Test trin for trin

1. **Uden mail ud** (`MAIL_MODE=log`), med en test-mail fra repoet. Tilføj midlertidigt `dispo@test.dk` til `ALLOWED_SENDERS`:
   ```bash
   curl -X POST https://cmr-worker.<konto>.workers.dev/ingest -H "x-test-token: <TEST_TOKEN>" \
        --data-binary @worker/test/fixtures/trip2.eml
   ```
   Svaret viser turnr. og status. Turen ses i Supabase (Table Editor → trips) og i `dispo.html`.
2. **Dispo-siden**: log ind → Chauffører → opret dig selv som chauffør med reg.nr. `BC11AAA` → kopiér linket.
3. **Mail ind**: skriv en fiktiv rutemail ud fra `parser/fixtures/trip2.txt` (emne `Driver Instruction Trip 26I99990003`) og send den fra din arbejdsmail til `cmr-test@beersniffer.dk`. Med `CONFIRM_INGEST=1` kommer der en kvittering.
4. **Mail ud**: sæt `MAIL_MODE = "brevo"`, `npx wrangler deploy`. Åbn chauffør-linket på telefonen → scan → send. Mailen med PDF kommer inden for et par minutter.
5. **Hvem kører?**: send en rutemail med et ukendt reg.nr. → dispo får en mail med et link pr. chauffør → klik → næste mail med samme reg.nr. tildeles automatisk.
6. **Manuel override** på dispo-siden: ret dato, flyt sendinger, luk en sending uden CMR, ret modtagere, lås op. Se loggen på turen.
7. **Offline**: flytilstand på telefonen → scan → "Venter på net" → net til → mailen kommer.
8. **Fejl**: send en almindelig mail til adressen → den videresendes til `FORWARD_TO`. Send fra en ukendt adresse → afvises.

## 7. Kendte grænser i testopsætningen

- Workers gratis-plan giver 10 ms CPU pr. kald. Rutemails ligger langt under, men står der *Exceeded CPU Limit* i loggen, så skift til Workers Paid (5 USD/md.).
- Brevo gratis: 300 mails pr. dag.
- Supabase gratis-projekter pauses efter 7 dage uden aktivitet. Workerens cron kalder databasen hvert minut og holder den vågen.
- Filer, der er uploadet, men aldrig indsendt (afbrudt midt i), slettes ikke automatisk endnu.
