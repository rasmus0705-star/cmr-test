# CMR-app · Test v1.1 · Spec

Erstatter v1. Nyt i v1.1: Cloudflare Worker i stedet for Gmail/Apps Script, Brevo til udgående mail, manuel override fra dispo, log på hver tur, beskedkø, automatisk sletning, færdig dispo-side og datalag til PWA'en.

## 1. Arkitektur

```
Diver → Outlook (dispo) ──videresend──▶ cmr-test@beersniffer.dk
                                          │ Cloudflare Email Routing
                                          ▼
                                   Cloudflare Worker  ──RPC (secret key)──▶  Supabase (EU)
                                   · email(): parse + ingest_trip              · Postgres + RLS
                                   · cron hvert minut: send CMR + beskeder     · Storage "cmr" (privat)
                                   · 07:30 daglig oversigt · 03:15 sletning    · Auth (dispo)
                                          │ Brevo API
                                          ▼
                                   Mails: CMR med PDF · "Hvem kører?" · kvittering · oversigt · skift

GitHub Pages:  index.html (chauffør-PWA, token-link)  ──RPC + upload (publishable key)──▶ Supabase
               dispo.html (login)                      ──RPC (bruger-JWT)───────────────▶ Supabase
               assign.html ("Hvem kører?"-link)        ──RPC (link_token)────────────────▶ Supabase
```

Al logik ligger i databasen som funktioner (testet i Postgres). Workeren og websiderne er tynde.

## 2. Begreber og status

| Begreb | Kilde | Tabel |
|---|---|---|
| Tur (= chartek nr.) | Emnet `Driver Instruction Trip <nr>` | `trips` |
| Stop | `Delivery:`-blok | `stops` |
| Sending (= én CMR) | `Cargo:`-linje; nøgle = Loading ref | `shipments` |
| Indsendelse | Chaufførens PDF | `cmr_docs` + storage |
| Log | Alle ændringer | `trip_log` |
| Beskeder | Mails fra systemet | `mail_outbox` |

Sending: `missing` → `queued` (indsendt) → `sent` (mail sendt). Dispo kan sætte `closed` (leveret uden CMR), `cancelled` eller åbne igen (`missing`). Forsvinder en sending fra en ny rutemail, bliver den `cancelled` (kun hvis den ikke er indsendt).

Indsendelse: `pending` → `sent`, eller `error` efter 3 forsøg (5 og 10 min. mellem forsøg). Ved `error` får dispo en mail.

## 3. Rutemailen

Parseren (`parser/diverParser.js`) er uændret fra v1 og bruges direkte af Workeren. Regler og eksempel står øverst i filen. Kort:
turnr. fra emnet · køretøjslinjen før `Load:` · hver `Cargo:` = sending · kobles til stop via postnr./by (tiebreak: Loading ref = Delivery Mark) · stop uden dato får seneste kendte dato (`dateEstimated`) · videresendte mails virker.
Workeren læser mailen med `postal-mime` (quoted-printable/Windows-1252 afkodes; findes kun HTML, laves tekst af den).

## 4. Flows

### 4.1 Mail ind (Worker `email()`)
1. Afsenderens From skal stå i `ALLOWED_SENDERS` (mail eller `@domæne`), ellers afvises mailen. Valgfrit: `REQUIRE_DMARC=1`.
2. Autosvar ignoreres. Mails, der ikke er rutemails, videresendes til `FORWARD_TO`.
3. `rpc ingest_trip(p, p_dispo_email = From, p_hauler_email = første To/Cc der ikke er appen eller afsenderen, p_subject, p_body)`.
4. Ukendt reg.nr. → `rpc queue_who_drives` (én gang pr. tur). Ellers kvittering til dispo, hvis `CONFIRM_INGEST=1`.

### 4.2 Matching
Ikke låst tur: trækkerens ID matcher præcis én aktiv chauffør → `auto`. Ellers alle ID'er → præcis én → `auto`. Ellers `unassigned` + "Hvem kører?".
Svar via link (`assign.html` → `assign_by_link`) eller fra dispo-siden: reg.nr. læres på chaufføren (`driver_ids.source = 'learned'`), seneste valg vinder. Turen låses ikke.

### 4.3 Manuel override (dispo)
- Alt dispo retter, **låser** turen (`trips.locked`): skift chauffør, flyt sendinger, ret dato, luk/annullér sending. Modtagere og lås op låser ikke.
- Låst tur + ny rutemail: intet ændres. Er reg.nr. ændret, får dispo en mail.
- Lås op → næste rutemail matcher igen (flyttede sendinger bliver hos den nye chauffør).
- Skift chauffør for hele turen (`assign_driver`) eller kun udvalgte sendinger (`move_shipments`, fx nedbrud midt på turen). Sendte sendinger bliver stående.
- Den forrige chauffør kan sende CMR'er for sendinger, der er flyttet fra ham, i **7 dage**.
- Vognmændene (begge, hvis de er forskellige) får mail ved skift. Manuelt skift lærer ikke reg.nr.
- Alt logges med tid og hvem.

### 4.4 Chauffør
Personligt link `APP_URL?t=<token>`. Data via `get_driver_data`. Indsendelse: upload til `cmr/<token>/<sending>/<job>-1.pdf`, derefter `submit_cmr(…, p_client_id)`. `client_id` gør gentagne forsøg sikre (én indsendelse giver én CMR). Udbakke i IndexedDB. Detaljer: `docs/INTEGRATION.md`.

### 4.5 Afsendelse (Worker cron hvert minut)
`pending_cmr(5)` → signerede links (24 t) → Brevo henter filerne selv (`attachment.url`) → `mark_cmr_sent`. Emne: `CMR 26I… · Ref TRO-000001 · AARHUS`, ved uden underskrift med `UDEN UNDERSKRIFT · ` foran. Reply-To = dispo. Derefter `pending_mail(10)` → Brevo → `mark_mail_sent`.

### 4.6 Påmindelser
Daglig oversigt hverdage 07:30 (dansk tid) til hver dispo med sendinger ≥ 1 dag over leveringsdato (`queue_digest`, højst én pr. dag). Dispo-siden viser det samme live.

### 4.7 Sletning (GDPR) – 03:15 hver nat
| Data | Slettes |
|---|---|
| Rå mailtekst | 7 dage efter modtagelse |
| CMR-filer i storage | 30 dage efter afsendelse (fejlede: 30 dage efter indsendelse) |
| Ture med stop, sendinger, indsendelser og log | 90 dage efter sidste ændring, når alt er afsluttet og filerne er slettet |
| Deaktiverede chauffører | 90 dage efter deaktivering |
| Sendte/fejlede beskeder | 30 dage |

Fristerne er variabler i `wrangler.toml` og aftales endeligt i databehandleraftalen. Appen er en postkasse, ikke et arkiv – speditøren gemmer CMR'en i eget system (bogføringsloven).

## 5. API (RPC i Supabase)

| Funktion | Kaldes af | Gør |
|---|---|---|
| `get_driver_data(token)` | chauffør (anon) | Egne ture, stop, sendinger, modtagere |
| `submit_cmr(token, shipment, kind, files[], recipients[], reason, note, gps, client_id)` | chauffør | Indsend CMR |
| `assign_link_info(link)` · `assign_by_link(link, driver)` | dispo via mail-link (anon) | "Hvem kører?" |
| `dispo_me` · `dispo_overview` · `dispo_trips(søg, scope)` · `dispo_trip(id)` · `dispo_drivers` | dispo (login) | Læsning |
| `assign_driver(trip, driver, reason, lock)` · `move_shipments(ids[], driver, reason)` | dispo | Skift chauffør |
| `set_stop_date` · `set_shipment_status` · `set_trip_recipients` · `set_trip_lock` · `resend_cmr` | dispo | Override |
| `save_driver(json)` · `add_driver_id` · `remove_driver_id` · `new_driver_token` · `set_driver_active` · `delete_driver` | dispo | Chauffører |
| `ingest_trip` · `queue_who_drives` · `pending_cmr` · `mark_cmr_sent` · `pending_mail` · `mark_mail_sent` · `queue_digest` · `files_to_purge` · `mark_files_purged` · `purge_old_data` | Worker (secret key) | Server-job |

Dispo-funktioner tjekker `is_dispatcher()` (mailen i JWT'en skal stå i `dispatchers`). Tabellerne har RLS: kun disponenter kan læse; anon ser intet. `mail_outbox` kan kun Workeren se.

## 6. Konfiguration

- `web/config.js`: `SUPABASE_URL`, `SUPABASE_ANON_KEY` (publishable), `APP_URL`, `BUCKET`.
- `worker/wrangler.toml` `[vars]`: se `docs/OPSAETNING.md`. Hemmeligheder: `SUPABASE_SERVICE_KEY`, `BREVO_API_KEY`, `TEST_TOKEN`.

## 7. Sikkerhed

- Chauffør-token (36 hex-tegn) virker som adgangskode. Nyt link = gammelt holder op med at virke. Deaktivering spærrer straks.
- Upload kun i mappen med eget token (storage-policy). `submit_cmr` tjekker, at filerne ligger der, og at sendingen er chaufførens.
- "Hvem kører?"-linket indeholder en hemmelig `link_token` pr. tur.
- Mail ind kun fra godkendte afsendere. Secret key kun i Worker-hemmeligheder.
- Repoet er offentligt: ingen rigtige rutemails, kun anonymiserede fixtures.

## 8. Filer

```
parser/            diverParser.js + test + anonymiserede fixtures
supabase/          schema.sql, storage.sql, test/ (stubs, adfærdstest, run.sh)
worker/            src/ (index, mail, supabase), test/ (8 test + .eml), wrangler.toml
web/               config.js, js/cmr-api.js, js/cmr-pdf.js, dispo.html, assign.html
tests/e2e/         browser-test af web-delen mod lokal Postgres (valgfri)
docs/              denne spec, OPSAETNING.md, INTEGRATION.md
```

## 9. Test

Kørt før levering:
- Parser: 5/5 (`node parser/diverParser.test.js`). De 3 rigtige mails afkodes korrekt med postal-mime.
- Database: 50+ adfærdstest i PostgreSQL 16 (`supabase/test/run.sh`), både som ny installation og som opgradering fra v1, og med pgcrypto i `extensions` som hos Supabase.
- Worker: 8 enhedstest (`npm test`) + ende-til-ende i Cloudflares lokale runtime (workerd) mod databasen: mail ind, afvisning, videresendelse, kvittering, "Hvem kører?", afsendelse med vedhæftning, genforsøg, låst tur, daglig oversigt, sletning.
- Web: 42 browsertest i headless Chrome (`tests/e2e/run.sh`): chauffør-API inkl. offline og genstart, PDF, dispo-siden (oversigt, tildel, ret dato, luk, flyt, modtagere, åbn fil, send igen, ture, chauffører), assign.html og afvisning af ikke-disponent.

Testplan i praksis: `docs/OPSAETNING.md` afsnit 6.

## 10. Åbne spørgsmål

- Hvad betyder `VIANL2` i rutemailen?
- Er "seneste kendte dato" ok for stop uden dato?
- Kan én CMR dække flere loading refs?
- Sender Diver altid en ny rutemail med samme turnr., når bilen skiftes?
- Er 7 dage passende for den forrige chaufførs kø?
- Hvem skal have CMR'en ud over dispo (kunde, arkiv-postkasse)?
- Slettefrister og underdatabehandlere (Supabase, Cloudflare, Brevo) skal godkendes af speditøren.
