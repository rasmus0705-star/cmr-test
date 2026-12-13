# CMR-app · Test v1 · Spec til implementering

Formål: et komplet testforløb fra rutemailen i Outlook til CMR'en ligger hos dispo – gratis, uden eget domæne.

Allerede færdigt og testet (ligger i denne pakke):
- `parser/diverParser.js` – læser Diver-rutemails. 5 tests består (`node parser/diverParser.test.js`), også på en videresendt Outlook-mail.
- `supabase/schema.sql` – tabeller, adgang og alle databasefunktioner. Testet på PostgreSQL 16 (se afsnit 9.1).
- `supabase/storage.sql` – billedlager med adgangsregler.

Skal bygges: chauffør-PWA (videre fra v0.2), `dispo.html`, `assign.html` og Apps Script-projektet.

---

## 1. Arkitektur

```
Diver ──mail──> Dispo (Outlook) ──videresend──> Vognmand
                                  └─cc──> cmr-test@gmail.com
                                                │
                                   Apps Script (hvert minut)
                                   ├─ læser mail → parseDiver() → rpc ingest_trip
                                   ├─ ukendt reg.nr. → mail "Hvem kører?" til dispo
                                   ├─ sender CMR-mails (Gmail) → rpc mark_cmr_sent
                                   └─ daglig oversigt over manglende CMR til dispo
                                                │
                                         Supabase (DB + storage)
                                         │                 │
             Chauffør-PWA (GitHub Pages) ┘                 └ dispo.html (GitHub Pages)
             rpc get_driver_data / submit_cmr                Supabase Auth (magic link)
             upload til storage "cmr"                        læser tabeller via RLS
```

| Del | Teknik | Nøgle |
|---|---|---|
| Chauffør-PWA, dispo-side, assign-side | Statiske filer på GitHub Pages (public repo) | Supabase **anon**-nøgle i `config.js` (offentlig efter design) |
| Database og filer | Supabase (gratis) | – |
| Mail ind og ud, tidsstyrede jobs | Gmail-testkonto + Google Apps Script | Supabase **service**-nøgle i Script Properties. Aldrig i repoet |

## 2. Begreber og datamodel

| Begreb | Kilde i rutemailen | Tabel |
|---|---|---|
| **Tur** (turnr. = chartek nr.) | Emnet: `Driver Instruction Trip 26I99990003` | `trips` |
| **Stop** | Hver `Delivery:`-blok | `stops` |
| **Sending** = én CMR | Hver `Cargo:`-linje under en `Loading:`-blok | `shipments` |
| Sendingens nøgle | `Loading ref` (= læssereferencen). Tom → `afsender>destination` | `shipments.ship_key` |
| Køretøj | Første linje: `trækker / trailer / andet ID` | `trips.truck/trailer/other_id/vehicle_ids` |
| CMR-indsendelse | Fra chaufføren (PDF eller billeder) | `cmr_docs` + storage `cmr` |

Sendingens status: `missing` → `queued` (chauffør har indsendt) → `sent` (mail afsendt). `cancelled` hvis sendingen forsvinder fra en opdateret rutemail, før den er sendt.

Chauffør ↔ køretøj: `driver_ids` (manuelt oprettet eller lært, når dispo vælger chauffør).

## 3. Rutemailen og parseren

Formatet er systemgenereret og ens i alle eksempler. Faste regler, ingen AI.

```
BC11AAA / BC22AAA /                                ← trækker / trailer / andet ID
Load: BE-9090 MELLE / ...                          ← oversigt (bruges ikke)
Unload: DK-9632 MØLDRUP / ...                      ← oversigt (bruges ikke)
Trip in KM: 1185
Loading: 2026/12/08 -                              ← læssested + dato
AFSENDER 2                  ← navn
TESTSTRAAT 2                            ← gade
BE-9042 GENT                                       ← land-postnr. by
Pickup Mark and No: TRO-000001
Pickup Comment: ANNOUNCE AT WAREHOUSE 35
Cargo: 2 CLL / 136.00 KG / .800 L                  ← sending (antal enhed / kg / lad-meter)
Content:
Loading ref: TRO-000001                            ← sendingens nøgle
Destination: DK-8000 AARHUS                        ← kobles til stop med samme postnr./by
: VIANL2 (ref: )                                   ← ignoreres
Delivery: 2026/12/15 7:00:00-12:00:00              ← stop + dato + tidsvindue ("Delivery: -" = ingen dato)
MODTAGER 3 / TESTVEJ 3 / DK-8000 AARHUS
Delivery Mark and No: TRO-000001
Delivery Comment: DKSAFE000000001
```

Regler (implementeret i `parser/diverParser.js`):
1. Turnr. fra emnet, ellers fra brødteksten. Ingen turnr. eller ingen `Load:` → fejl.
2. Køretøjslinjen = sidste ikke-tomme linje før `Load:`. ID'er ensrettes (`A–Z0–9`).
3. Sending kobles til stop hvor `postnr./by` = `Destination`. Flere kandidater → `Loading ref = Delivery Mark and No` afgør. Ingen/flere → advarsel i `warnings`.
4. Stop uden dato får turens seneste kendte leveringsdato og `dateEstimated: true`.
5. Videresendte mails (`VS:`/`FW:`, hilsen og Outlook-header øverst) giver samme resultat.
6. Mailen kommer som quoted-printable Windows-1252. Brug altid den afkodede plain-text-del (Apps Script: `message.getPlainBody()`).

Output (forkortet):
```json
{ "tripNo": "26I99990003",
  "vehicles": { "truck": "BC11AAA", "trailer": "BC22AAA", "other": "", "ids": ["BC11AAA","BC22AAA"] },
  "km": 1185,
  "loads": [ { "seq": 2, "name": "...", "date": "2026-12-08", "comment": "ANNOUNCE AT WAREHOUSE 35", "cargo": [...] } ],
  "stops": [ { "seq": 3, "name": "MODTAGER 3", "street": "TESTVEJ 3", "postal": "DK-8000 AARHUS",
               "place": { "country": "DK", "zip": "8000", "city": "AARHUS" },
               "date": "2026-12-15", "dateEstimated": true, "from": null, "to": null, "mark": "TRO-000001", "comment": "DKSAFE000000001" } ],
  "shipments": [ { "key": "REF:TRO000001", "loadingRef": "TRO-000001",
                   "pickup": { "seq": 2, "name": "...", "city": "GENT", "date": "2026-12-08" },
                   "goods": { "qty": 2, "unit": "CLL", "kg": 136, "ldm": 0.8, "content": "" },
                   "dest": "DK-8000 AARHUS", "stopSeq": 3, "stopAmbiguous": false } ],
  "warnings": [] }
```

Fixtures i `parser/fixtures/` er **anonymiserede** kopier af de tre rigtige mails (navne, gader, reg.nr. og referencer er udskiftet; postnumre og byer er bevaret). Læg aldrig rigtige rutemails i repoet – det er public.

## 4. Flows

### 4.1 Indlæsning af rutemail (Apps Script `ingestMail`, hvert minut)
1. `GmailApp.search('subject:"Driver Instruction Trip" is:unread newer_than:14d')`.
2. For hver ulæst besked: tjek at afsenderen er tilladt (Script Property `ALLOWED_SENDERS`: mails eller `@domæne`). Ellers label `cmr-afvist` og markér læst.
3. `parseDiver(msg.getSubject(), msg.getPlainBody())`.
4. `POST {SUPABASE_URL}/rest/v1/rpc/ingest_trip` med body
   `{ p: parsed, p_dispo_email: <afsender>, p_hauler_email: <første To>, p_subject, p_body }`.
5. Markér beskeden læst. Fejl → label `cmr-fejl`, markér læst, mail til `ADMIN_EMAIL` med fejlen og turnr.
6. `parsed.warnings` ikke tom → kort mail til `ADMIN_EMAIL`.
7. Svar `assign_status = 'unassigned'` og `asked_at = null` → send "Hvem kører?" (4.2) og `PATCH /rest/v1/trips?id=eq.<id>` med `{ asked_at: now }`.

Samme turnr. igen = opdatering (ingen dubletter). Status på sendte CMR'er bevares. Er turen valgt manuelt af dispo, ændres chaufføren ikke.

### 4.2 Chauffør-matching og "Hvem kører?"
Sker i `ingest_trip`:
1. Trækkerens ID matcher præcis én aktiv chauffør → tildelt (`auto`).
2. Ellers: alle ID'er fra mailen matcher præcis én chauffør → tildelt.
3. Ellers `unassigned`.

"Hvem kører?"-mail til dispo (dansk): turnr., reg.nr., første stop og dato + én linje pr. aktiv chauffør med link
`{APP_URL}assign.html?l=<trips.link_token>&d=<drivers.id>`.
`assign.html` kalder `rpc assign_by_link(p_link_token, p_driver_id)` og viser "Tur X er givet til Y". Funktionen lærer trækkerens reg.nr. på chaufføren (`driver_ids.source = 'learned'`); seneste valg vinder over tidligere lærte koblinger. Næste tur med samme reg.nr. tildeles automatisk.

### 4.3 Chauffør-PWA
Personligt link: `{APP_URL}?t=<drivers.token>`. Token gemmes i `localStorage` og fjernes fra adresselinjen (`history.replaceState`). Uden token: vis "Brug linket fra din disponent".

Data: `rpc get_driver_data(p_token)` ved åbning, ved "opdater" og hvert 60. sekund mens appen er synlig. Seneste svar caches i `localStorage`, så appen kan åbnes uden net.

**Fane "Mangler CMR"** (startskærm, rødt tal = antal):
- Sendinger med status `missing` eller `queued`, hvis stop-dato ≤ i morgen. Sortering: forsinket → i dag → i morgen → i kø.
- Grupperet pr. stop: stopnavn, by, tidsvindue, kommentar. Under stoppet ét kort pr. sending:
  `Forsinket 1 dag` / `I dag` / `I morgen` / `I kø` · `Loading ref` (ellers "Fra <by>") · gods ("2 CLL · 136 kg") · knap **Scan CMR** · lille knap **Uden underskrift**.
- `dateEstimated` vises som "ca." foran datoen.
- Tom liste: stort flueben "Alle CMR er sendt" + næste kommende stop.

**Fane "Mine ture"**: aktive, kommende, afsluttede (14 dage). Kort: turnr., næste stop, "1 af 3 CMR sendt", pil. Tur-detalje: chartek/turnr., køretøj, alle stop med sendinger og status.

**Min bil** (tryk på nummerpladen): navn, vognmand, ID'er (kun visning i v1), sprog.

**Scan** som prototypen (ramme, kvalitetstjek, flere sider, galleri, lygte). Resultat: **én PDF pr. sending** (A4 stående, en side pr. billede, jsPDF fra CDN, fastlåst version). **Uden underskrift**: JPEG'er med stempel (dato, tid, GPS, turnr., Loading ref) + årsag + bemærkning.

**Send**:
- Modtagere forudfyldt med `trip.dispoEmail` (+ `CC_DEFAULT` fra `config.js`, hvis sat). Chaufførens gemte modtagere (`contacts`) kan slås til. Ny e-mail kan tilføjes.
- Upload: `storage.from('cmr').upload('<token>/<shipmentId>/<uuid>.pdf', blob)`.
- Derefter `rpc submit_cmr(p_token, p_shipment_id, p_kind, p_files, p_recipients, p_reason, p_note, p_gps)`.
- **Udbakke** (IndexedDB): alt gemmes lokalt først og slettes først, når upload + RPC er lykkedes. Forsøges ved start, ved `online`-event og hvert 30. sekund. Status "I kø" vises lokalt med det samme.

Sprog: `driver.lang` som standard, chaufføren kan skifte lokalt. Mails til dispo er altid på dansk.
Datoer: "i dag" beregnes i telefonens tidszone.

### 4.4 Afsendelse af CMR (Apps Script `sendCmr`, hvert minut)
1. `GET /rest/v1/cmr_docs?status=eq.pending&order=created_at&limit=10&select=*,drivers(name,hauler_name),shipments(*,stops(*),trips(trip_no,truck,trailer))`.
2. Hent filer: `GET /storage/v1/object/cmr/<sti>` (service-nøgle) → blobs.
3. `GmailApp.sendEmail(recipients.join(','), emne, tekst, { attachments, name: 'CMR-app (test)' })`.
4. `rpc mark_cmr_sent(p_id, true)` · ved fejl `mark_cmr_sent(p_id, false, fejltekst)` (3 forsøg, derefter `error`).

Emne: `CMR – Tur 26I99990003 – TRO-000001 – BC11AAA`
Uden Loading ref: `CMR – Tur 26I99990003 – Melle → Mariager – BC11AAA`
Uden underskrift: emnet starter med `UDEN UNDERSKRIFT –`.

Tekst (dansk):
```
Tur (chartek): 26I99990003
Loading ref: TRO-000001
Fra: AFSENDER 2, BE-9042 GENT
Til: MODTAGER 3, TESTVEJ 3, DK-8000 AARHUS (stop 3)
Gods: 2 CLL · 136 kg
Leveret: 15.12.2026 09:41
Chauffør: <navn> (<vognmand>)
Køretøj: BC11AAA / BC22AAA
[Årsag / Bemærkning / GPS ved uden underskrift]
Vedhæftet: 1 PDF (2 sider)
```

### 4.5 Påmindelser (test-version)
- Appen: rød markering og tal på fanen "Mangler CMR".
- Apps Script `dailyDigest` (hverdage kl. 07:30): `GET /rest/v1/missing_cmr?days_late=gte.1` → én mail pr. `dispo_email` med listen og link til `dispo.html`.
- Rigtig push til telefonen er uden for v1 (kræver en server, der sender web push).

### 4.6 Dispo-side (`dispo.html`, dansk, desktop først)
- Login: Supabase Auth magic link (`signInWithOtp`). Kun mails i `dispatchers` ser data (RLS).
- **Mangler CMR**: fra viewet `missing_cmr`, sorteret efter `days_late`. Rød ≥ 1 dag, gul i dag.
- **Ture**: liste med chauffør og status. Filter "uden chauffør" med dropdown → `rpc assign_driver`.
- **Tur-detalje**: stop, sendinger, indsendte CMR'er med links (`createSignedUrl`, 1 time).
- **Chauffører**: opret og ret (navn, telefon, sprog, vognmand, ID'er), deaktivér. Vis personligt link med kopiér-knap. Nyt token = nyt link.

## 5. Apps Script

`appsscript.json`: `"timeZone": "Europe/Copenhagen"`, `"runtimeVersion": "V8"`.

Filer: `Code.gs` (jobs), `diverParser.gs` (kopi af `parser/diverParser.js` – virker uændret, definerer global `parseDiver`).

Script Properties:

| Navn | Eksempel |
|---|---|
| `SUPABASE_URL` | `https://xxxx.supabase.co` |
| `SUPABASE_SERVICE_KEY` | service_role-nøgle (hemmelig) |
| `APP_URL` | `https://<bruger>.github.io/cmr-test/` |
| `ALLOWED_SENDERS` | `@speditoer.dk,dispo@eksempel.dk` |
| `ADMIN_EMAIL` | din mail |

REST-kald: headers `apikey: <service>`, `Authorization: Bearer <service>`, `Content-Type: application/json`. RPC: `POST /rest/v1/rpc/<navn>`.

`setup()` (køres én gang manuelt): opretter triggere `ingestMail` og `sendCmr` hvert minut og `dailyDigest` kl. 07:30, og beder om Gmail-tilladelser.

Grænser: Gmail har en daglig grænse for antal modtagere via Apps Script, og den er lav på gratis konti. Det rækker til test, men ikke til drift. Hver kørsel må højst vare 6 minutter, så behandl højst 10 beskeder pr. kørsel.

## 6. Sikkerhed og data

- Repoet er public: kun anon-nøgle i `config.js`. Service-nøglen ligger kun i Apps Script.
- Chauffører har ingen tabeladgang – kun `get_driver_data`, `submit_cmr` og upload til egen mappe (kræver gyldigt token).
- `assign_by_link` kræver turens hemmelige `link_token`.
- `ingest_trip` og `mark_cmr_sent` kan kun kaldes med service-nøglen.
- Gmail-testkontoen skal have totrinsbekræftelse.
- Kun anonymiserede eksempler i repoet. Testdata slettes efter testen.

## 7. Filer i repoet

```
index.html            chauffør-PWA (videre fra v0.2)
dispo.html            dispo-side
assign.html           "Hvem kører?"-knap
config.js             SUPABASE_URL, SUPABASE_ANON_KEY, CC_DEFAULT
sw.js, manifest.webmanifest, ikoner
parser/               diverParser.js, test, fixtures (anonymiserede)
supabase/             schema.sql, storage.sql
apps-script/          Code.gs, diverParser.gs, appsscript.json
```

## 8. Opsætning trin for trin

1. **Supabase**: nyt projekt → SQL Editor → kør `schema.sql`, derefter `storage.sql`.
   `insert into dispatchers values ('<dispo-mail>', '<navn>');`
   Authentication → URL Configuration: Site URL = `APP_URL`, tilføj `APP_URL + dispo.html` som redirect.
2. **GitHub**: repo med filerne fra afsnit 7, `config.js` udfyldt. Settings → Pages → `main` / root.
3. **Gmail + Apps Script**: ny Gmail-konto → script.google.com → nyt projekt → filerne fra `apps-script/` → Script Properties → kør `setup()`.
4. **Chauffører**: opret i `dispo.html` med reg.nr. og sprog → send personligt link (SMS/WhatsApp) → chaufføren åbner og føjer til hjemmeskærm.
5. **Dispo**: når rutemailen videresendes til vognmanden, sættes testadressen på cc.

## 9. Test

### 9.1 Allerede kørt
- `node parser/diverParser.test.js` → 5/5 OK (de tre mails + videresendt variant + fejl).
- `schema.sql` kørt to gange på PostgreSQL 16 med Supabase-roller. Verificeret: tildeling auto/unassigned, genindlæsning uden dubletter, annullering og genoprettelse af sending, estimerede datoer, anon ser ingen tabeller, forkert token/filsti/fremmed sending afvises, `submit_cmr` filtrerer ugyldige modtagere, `mark_cmr_sent` med genforsøg, `assign_by_link` lærer reg.nr., manuel tildeling bevares, ny tur med lært reg.nr. tildeles automatisk, `missing_cmr` viser dage forsinket, kun disponenter ser data.

### 9.2 Testplan i praksis
Testchauffører: A = trækker fra mail 1 (bulgarsk), B = trækker fra mail 2 (rumænsk). Mail 3's trækker oprettes **ikke** (tester "Hvem kører?").

| # | Scenarie | Forventet |
|---|---|---|
| 1 | Videresend mail 1 med cc | Tur oprettet inden for 2 min, hos A, 1 sending, Randers |
| 2 | Videresend mail 2 | Hos B: 3 stop, 6 sendinger (Mølldrup 1, Mariager 2, Aarhus 3). Mariager og Aarhus står med "ca." dato |
| 3 | Videresend mail 3 | Dispo får "Hvem kører?" → vælger C via link → turen vises hos C, står som forsinket |
| 4 | Videresend mail 3 igen | Ingen dublet, stadig hos C |
| 5 | A scanner og sender mail 1 | CMR-mail hos dispo med PDF, korrekt emne. Sendingen forsvinder fra "Mangler CMR" |
| 6 | B scanner én af Aarhus-sendingerne | Kun den sending bliver sendt, de to andre mangler stadig |
| 7 | Uden underskrift (Mariager) | Billeder med stempel + årsag i mailen, emne starter med "UDEN UNDERSKRIFT" |
| 8 | Flytilstand → scan → send → net igen | "I kø" → sendes automatisk |
| 9 | Dårligt billede | Afvises med besked på chaufførens sprog |
| 10 | Dagen efter forventet levering | Daglig oversigt til dispo kl. 07:30 med manglende sendinger |
| 11 | Mail fra ukendt afsender med samme emne | Afvises (label `cmr-afvist`) |
| 12 | Tilføj ekstra modtager ved afsendelse | Modtageren får mailen og er gemt til næste gang |

Accept: alle 12 scenarier gennemført uden manuel indgriben i databasen.

## 10. Uden for v1
Rigtig push-notifikation, eget domæne til mail, delte sendinger over flere ture, foto ved afhentning, flere speditører, e-CMR.

## 11. Åbne punkter
- `: VIANL2 (ref: )` ignoreres. Afklar om den betyder noget.
- Regel for manglende leveringsdato (turens seneste kendte dato) – bekræft i test.
- Aarhus-eksemplet giver tre CMR'er (én pr. Loading ref). Hvis én CMR i praksis dækker flere referencer, tilføjes "én CMR for flere sendinger" i v2.
- Videresendt mail fra dispos Outlook skal testes tidligt (scenarie 1). Parseren er testet med en simuleret Outlook-videresendelse.
