# CMR-app · v1.2 · Spec

Nyt i v1.2: **firmaer** (flere speditører i samme installation eller én pr. installation), roller (disponent/administrator), indstillinger pr. firma, **forbrug** som grundlag for afregning pr. sending, alarmer og status-side, Microsoft-login som mulighed og **nummererede databasemigreringer**.
v1.1 (Worker, Brevo, manuel override, log, beskedkø, sletning, dispo-side, PWA-datalag) gælder fortsat.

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

Firma findes ud fra modtageradressen (orgs.inbound_address) → afsenderregler, kopi-modtagere, frister m.m. fra firmaets indstillinger.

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
| Firma | Én speditør med indstillinger og pris | `orgs` |
| Disponent | Bruger i et firma, rolle `admin` eller `dispatcher` | `dispatchers` (org_id, email) |
| Forbrug | Hændelser til afregning (overlever sletning) | `usage_events`, viewet `usage_monthly` |

Sending: `missing` → `queued` (indsendt) → `sent` (mail sendt). Dispo kan sætte `closed` (leveret uden CMR), `cancelled` eller åbne igen (`missing`). Forsvinder en sending fra en ny rutemail, bliver den `cancelled` (kun hvis den ikke er indsendt).

Indsendelse: `pending` → `sent`, eller `error` efter 3 forsøg (5 og 10 min. mellem forsøg). Ved `error` får dispo en mail.

## 3. Rutemailen

Parseren (`parser/diverParser.js`) er uændret fra v1 og bruges direkte af Workeren. Regler og eksempel står øverst i filen. Kort:
turnr. fra emnet · køretøjslinjen før `Load:` · hver `Cargo:` = sending · kobles til stop via postnr./by (tiebreak: Loading ref = Delivery Mark) · stop uden dato får seneste kendte dato (`dateEstimated`) · videresendte mails virker.
Workeren læser mailen med `postal-mime` (quoted-printable/Windows-1252 afkodes; findes kun HTML, laves tekst af den).

## 4. Flows

### 4.1 Mail ind (Worker `email()`)
1. `org_for_inbound(modtageradresse)` finder firmaet. Ukendt adresse → videresendes til `FORWARD_TO`. Én installation med ét firma uden adresse → det firma.
2. Afsenderens From skal stå i firmaets godkendte afsendere (reserve: `ALLOWED_SENDERS`), ellers afvises mailen. Valgfrit: `REQUIRE_DMARC=1`.
3. Autosvar ignoreres. Mails, der ikke er rutemails, videresendes til `FORWARD_TO`.
4. `rpc ingest_trip(p, p_dispo_email = From, p_hauler_email = første To/Cc der ikke er appen eller afsenderen, p_subject, p_body, p_org_id)`. Turnr. er unikt inden for firmaet, og chauffører matches kun blandt firmaets egne.
5. Ukendt reg.nr. → `rpc queue_who_drives` (én gang pr. tur). Ellers kvittering til dispo, hvis firmaet har slået det til.

### 4.2 Matching
Ikke låst tur: trækkerens ID matcher præcis én aktiv chauffør → `auto`. Ellers alle ID'er → præcis én → `auto`. Ellers `unassigned` + "Hvem kører?".
Svar via link (`assign.html` → `assign_by_link`) eller fra dispo-siden: reg.nr. læres på chaufføren (`driver_ids.source = 'learned'`), seneste valg vinder. Turen låses ikke.

### 4.3 Manuel override (dispo)
- Alt dispo retter, **låser** turen (`trips.locked`): skift chauffør, flyt sendinger, ret dato, luk/annullér sending. Modtagere og lås op låser ikke.
- Låst tur + ny rutemail: intet ændres. Er reg.nr. ændret, får dispo en mail.
- Lås op → næste rutemail matcher igen (flyttede sendinger bliver hos den nye chauffør).
- Skift chauffør for hele turen (`assign_driver`) eller kun udvalgte sendinger (`move_shipments`, fx nedbrud midt på turen). Sendte sendinger bliver stående.
- Den forrige chauffør kan sende CMR'er for sendinger, der er flyttet fra ham, i **7 dage** (firmaets indstilling).
- Vognmændene (begge, hvis de er forskellige) får mail ved skift. Manuelt skift lærer ikke reg.nr.
- Alt logges med tid og hvem.

### 4.4 Chauffør
Personligt link `APP_URL?t=<token>`. Data via `get_driver_data`. Indsendelse: upload til `cmr/<token>/<sending>/<job>-1.pdf`, derefter `submit_cmr(…, p_client_id)`. `client_id` gør gentagne forsøg sikre (én indsendelse giver én CMR). Udbakke i IndexedDB. Detaljer: `docs/INTEGRATION.md`.

### 4.5 Afsendelse (Worker cron hvert minut)
`pending_cmr(5)` → signerede links (24 t) → Brevo henter filerne selv (`attachment.url`) → `mark_cmr_sent`. Emne: `CMR 26I… · Ref TRO-000001 · AARHUS`, ved uden underskrift med `UDEN UNDERSKRIFT · ` foran. Reply-To = dispo. Derefter `pending_mail(10)` → Brevo → `mark_mail_sent`.

### 4.6 Firmaer, roller og indstillinger
- En disponent kan være med i flere firmaer og skifter i toppen af dispo-siden (`dispo_select_org`). Rollen gælder pr. firma.
- **Administrator** styrer under Indstillinger: godkendte afsendere, faste kopi-modtagere af alle CMR'er, afsendernavn, svar-adresse, kvittering, daglig oversigt, frist for forrige chauffør, alarmmodtagere og -grænse, slettefrister og brugere.
- Indgående adresse, pris og gratis antal sættes af den, der driver platformen (SQL/secret key).
- Disponenter kan kun læse eget firmas data direkte; alle ændringer går gennem funktionerne (RLS + `_check_trip`/`_check_driver`).

### 4.7 Forbrug og afregning
Hændelser i `usage_events`: `trip` (ny tur), `shipment_done` (første gang en sendings CMR er sendt – tælles én gang, også ved gensendelse), `shipment_closed` (lukket uden CMR), `cmr_mail`, `mail`. `usage_monthly` samler pr. firma og måned med beløb = (sendinger − gratis) × pris. Administratoren ser det under Forbrug og kan hente CSV. Gemmes 6 år.

### 4.8 Overvågning
Hver time 09–16 på hverdage (`queue_alerts`): alarm, hvis der ikke er kommet rutemails i X timer (mandag tæller weekenden ikke med), og hvis CMR'er er fejlet eller har ventet over 30 min. Højst én af hver pr. firma pr. dag, til firmaets alarmmodtagere (ellers administratorer) + `ADMIN_EMAIL`. `/health?deep=1` svarer 503 ved problemer – til ekstern overvågning.

### 4.9 Påmindelser
Daglig oversigt hverdage 07:30 (dansk tid) til hver dispo med sendinger ≥ 1 dag over leveringsdato (`queue_digest`, højst én pr. dag). Dispo-siden viser det samme live.

### 4.10 Sletning (GDPR) – 03:15 hver nat
| Data | Slettes |
|---|---|
| Rå mailtekst | 7 dage efter modtagelse |
| CMR-filer i storage | 30 dage efter afsendelse (fejlede: 30 dage efter indsendelse) |
| Ture med stop, sendinger, indsendelser og log | 90 dage efter sidste ændring, når alt er afsluttet og filerne er slettet |
| Deaktiverede chauffører | 90 dage efter deaktivering |
| Sendte/fejlede beskeder | 30 dage |

Fristerne står pr. firma (Indstillinger) og aftales i databehandleraftalen. Forbrugstal gemmes 6 år (afregningsgrundlag). Appen er en postkasse, ikke et arkiv – speditøren gemmer CMR'en i eget system (bogføringsloven).

## 5. API (RPC i Supabase)

| Funktion | Kaldes af | Gør |
|---|---|---|
| `get_driver_data(token)` | chauffør (anon) | Egne ture, stop, sendinger, modtagere |
| `submit_cmr(token, shipment, kind, files[], recipients[], reason, note, gps, client_id)` | chauffør | Indsend CMR |
| `assign_link_info(link)` · `assign_by_link(link, driver)` | dispo via mail-link (anon) | "Hvem kører?" |
| `dispo_me` · `dispo_select_org` · `dispo_overview` · `dispo_trips(søg, scope)` · `dispo_trip(id)` · `dispo_drivers` · `dispo_settings` | dispo (login) | Læsning, skift firma |
| `save_settings(json)` · `dispo_members` · `save_member` · `remove_member` · `dispo_usage(måneder)` | administrator | Indstillinger, brugere, forbrug |
| `assign_driver(trip, driver, reason, lock)` · `move_shipments(ids[], driver, reason)` | dispo | Skift chauffør |
| `set_stop_date` · `set_shipment_status` · `set_trip_recipients` · `set_trip_lock` · `resend_cmr` | dispo | Override |
| `save_driver(json)` · `add_driver_id` · `remove_driver_id` · `new_driver_token` · `set_driver_active` · `delete_driver` | dispo | Chauffører |
| `org_for_inbound` · `ingest_trip` · `queue_who_drives` · `pending_cmr` · `mark_cmr_sent` · `pending_mail` · `mark_mail_sent` · `queue_digest` · `queue_alerts` · `health` · `files_to_purge` · `mark_files_purged` · `purge_old_data` | Worker (secret key) | Server-job |

Dispo-funktioner finder brugerens firma med `my_org()` (mailen i JWT'en + valgt firma) og afviser alt uden for firmaet. Tabellerne har RLS med kun-læse-regler pr. firma; anon ser intet. `mail_outbox` og `usage_monthly` kan kun Workeren/platformen se.

## 6. Konfiguration

- `web/config.js`: `SUPABASE_URL`, `SUPABASE_ANON_KEY` (publishable), `APP_URL`, `BUCKET`, `MICROSOFT_LOGIN`.
- `worker/wrangler.toml` `[vars]`: se `docs/OPSAETNING.md`. Hemmeligheder: `SUPABASE_SERVICE_KEY`, `BREVO_API_KEY`, `TEST_TOKEN`.
- Pr. firma i databasen (`orgs`): se 4.6.
- Databaseændringer: nye filer i `supabase/migrations/<tidsstempel>_<navn>.sql`, kørt med `supabase/migrate.sh` eller `supabase db push`. Gamle filer rettes aldrig.

## 7. Sikkerhed

- Chauffør-token (36 hex-tegn) virker som adgangskode. Nyt link = gammelt holder op med at virke. Deaktivering spærrer straks.
- Upload kun i mappen med eget token (storage-policy). `submit_cmr` tjekker, at filerne ligger der, og at sendingen er chaufførens.
- "Hvem kører?"-linket indeholder en hemmelig `link_token` pr. tur.
- Mail ind kun fra godkendte afsendere. Secret key kun i Worker-hemmeligheder.
- Repoet er offentligt: ingen rigtige rutemails, kun anonymiserede fixtures.

## 8. Filer

```
parser/            diverParser.js + test + anonymiserede fixtures
supabase/          migrations/ (v1.1 base + storage, v1.2 firmaer), migrate.sh, test/ (stubs, adfærdstest, run.sh)
worker/            src/ (index, mail, supabase), test/ (9 test + .eml), wrangler.toml
web/               config.js, js/cmr-api.js, js/cmr-pdf.js, dispo.html, assign.html
tests/e2e/         browser-test af web-delen + Worker-mock mod lokal Postgres (valgfri)
docs/              denne spec, OPSAETNING.md, INTEGRATION.md, NY-KUNDE.md, IT-PAKKE.md, CODEX.md
```

## 9. Test

Kørt før levering:
- Parser: 5/5 (`node parser/diverParser.test.js`).
- Database: 72 adfærdstest i PostgreSQL 16 (`supabase/test/run.sh`): alt fra v1.1 + adskillelse mellem to firmaer (samme turnr. og samme reg.nr. i begge, 6 forsøg på at læse/rette andet firmas data afvist, filadgang), roller, indstillinger, kopi-modtagere, firmaskift, forbrug (gensendelse tæller ikke dobbelt), pris, alarmer (ingen falsk alarm mandag, kun én pr. dag, ikke i weekenden) og health. Opgradering af en v1.1-database med data testet, og v1.2-migreringen kan køres to gange uden fejl.
- Worker: 9 enhedstest + ende-til-ende i Cloudflares lokale runtime mod v1.2-databasen: firma ud fra modtageradresse, afvisning efter firmaets regler, ukendt adresse, afsendernavn/svar-adresse pr. firma, kopi-modtager på CMR, forbrug, alarm, `/health?deep=1`.
- Web: 51 browsertest i headless Chrome (`tests/e2e/run.sh`): alt fra v1.1 + firmanavn og admin-menu, kopi-modtager på turen, indstillinger (gem, ugyldig mail), tilføj bruger, forbrug + CSV, skift firma (ser ikke det andet firmas ture).

Testplan i praksis: `docs/OPSAETNING.md` afsnit 8.

## 10. Åbne spørgsmål

- Hvad betyder `VIANL2` i rutemailen?
- Er "seneste kendte dato" ok for stop uden dato?
- Kan én CMR dække flere loading refs?
- Sender Diver altid en ny rutemail med samme turnr., når bilen skiftes?
- Slettefrister og underdatabehandlere (Supabase, Cloudflare, Brevo) skal godkendes af speditøren.
- Forretningsmodel: fast pris pr. firma, pris pr. sending eller licens til egen installation? (Systemet tæller allerede, så alle tre er mulige.)
