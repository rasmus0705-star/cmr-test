# Opgaver til Codex – opgradering fra v1.1 til v1.2

Kopiér én opgave ad gangen. Koden er færdig og testet. Ny installation fra bunden: følg `OPSAETNING.md` i stedet.

## Den kørende CMR-pilot

Piloten bruger skemaet `cmr_pilot` i Rom-sniffers Supabase-projekt og en særskilt Storage-bucket. Kør de nummererede standardfiler på et dedikeret CMR-projekt. Til piloten genererer `node supabase/render-pilot-v12.mjs` en særskilt, samlet transaktion, der beholder pilotens eksisterende API-adresser og begrænser PDF-filer til det valgte firma.

Efter migreringen skal testfirmaets indgående adresse og afsenderliste sættes i pilotskemaet. Deploy derefter den opdaterede Edge Function `cmr-pilot-mail` og Workeren med `PILOT_ORGS=1`. Pilotens automatiske afsendelse og sletning skal fortsat styres via pilotens særskilte konfiguration. `/health?deep=1` kan kontrolleres uden at sende mails.

## Opgave 1 · Opdatér repoet
> Opdatér repoet med v1.2-pakken:
> - Erstat `supabase/schema.sql` og `supabase/storage.sql` med mappen `supabase/migrations/` (samme indhold + ny v1.2-fil) og tilføj `supabase/migrate.sh` og `supabase/test/`.
> - Erstat `worker/src/*`, `worker/test/*` og `worker/package.json`. I `worker/wrangler.toml`: behold vores egne værdier, men tilføj/ret `ADMIN_EMAIL` og fjern `CONFIRM_INGEST`, `FILE_DAYS`, `TRIP_DAYS`, `RAW_DAYS`, `DRIVER_DAYS` (de står nu pr. firma i databasen).
> - Erstat `dispo.html`, `assign.html`, `js/cmr-api.js`, `js/cmr-pdf.js` i Pages-roden. I `config.js`: behold vores værdier og tilføj `MICROSOFT_LOGIN: false`.
> - Erstat `tests/` og `docs/`.
> Kør `node parser/diverParser.test.js` og `cd worker && npm install && npm test`.

## Opgave 2 · Opgradér databasen
> Kør `supabase/migrations/20261215000000_v1_2_orgs_usage.sql` i Supabase SQL Editor (kun den fil – de to første er kørt i v1.1). Giv derefter firmaet navn og adresse:
> ```sql
> update orgs set name = 'Testspeditør', slug = 'test', inbound_address = 'cmr-test@beersniffer.dk' where slug = 'standard';
> select email, role from dispatchers;   -- eksisterende disponenter er nu administratorer
> ```

## Opgave 3 · Deploy Workeren
> `cd worker && npx wrangler deploy`. Tjek `https://cmr-worker.<konto>.workers.dev/health?deep=1` (skal give `"ok": true`). Opret evt. et gratis tjek hos UptimeRobot på samme adresse.

## Opgave 4 · Indstillinger og test
> Log ind på `dispo.html` → **Indstillinger**: indsæt godkendte afsendere (samme som `ALLOWED_SENDERS` i dag), evt. en kopi-modtager og slettefrister. Send en fiktiv rutemail til `cmr-test@beersniffer.dk` → kvittering med firmanavn som afsender. Scan en test-CMR → mailen har kopi til kopi-modtageren. **Forbrug** viser tallene for måneden.

## Opgave 5 · Firmanavn i chauffør-appen (lille)
> `CMR.load()` returnerer nu `data.org.name`. Vis det diskret i toppen af PWA'en (fx under logoet), så chaufføren kan se, hvilken speditør han kører for.
