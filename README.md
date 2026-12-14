# CMR · Test v1.1

[Chaufførappen](https://rasmus0705-star.github.io/cmr-test/), [eksempeldemoen](https://rasmus0705-star.github.io/cmr-test/?demo=1) og [dispo-siden](https://rasmus0705-star.github.io/cmr-test/dispo.html) bruger samme GitHub Pages-site. Pilotens personlige chaufførlinks viser fiktive ture fra Rom-sniffers Supabase-projekt. Brug det særskilte demolink til at afprøve appen med browserens eksempeldata.

## Arbejdsgang

Chaufførappen laver én PDF pr. sending og gemmer den i en lokal udbakke, indtil Supabase accepterer indsendelsen. Det gælder også leveringer uden underskrift. Dispo-siden bruger Supabase-login med e-mail og adgangskode og viser ture, sendinger, dokumenter og tildelinger.

Cloudflare-Workeren er v1.1's mailintegration. Den bruger Diver-parseren til indgående rutemails og Brevo til udgående mail. Den delte pilot bruger Cloudflare til modtagelse og en særskilt opsætning til test af udgående mail. Apps Script-filerne hører til v1.0.

- [Mail i den delte pilot](docs/PILOT-MAIL.md)
- [Opsætning af Supabase, Cloudflare og Brevo](docs/OPSAETNING.md)
- [Implementering og testplan](docs/SPEC-cmr-test-v1.1.md)
- [Datalaget i chaufførappen](docs/INTEGRATION.md)
- [Opgaverne i rækkefølge](docs/CODEX.md)

Brug kun anonymiserede rutemails i det offentlige repository. Læg kun Supabases offentlige nøgle i `config.js`. Workerens hemmeligheder sættes i Cloudflare.

## Delt Supabase-projekt (pilot)

`cmr_pilot` indeholder kun pilotens CMR-tabeller. Appen bruger de navngivne RPC-funktioner i [supabase/pilot-access.sql](supabase/pilot-access.sql) og den private Storage-bucket `cmr-pilot`. Dispo-siden har sin egen lokale login-session og får adgang via disponentlisten i pilotskemaet. På et dedikeret projekt bruges standardnavnene og den almindelige `cmr`-bucket.

## Lokale tests

- Parser: `node parser/diverParser.test.js`
- Worker: `npm ci` og `npm test` fra `worker/`.
- Database og browser: se `supabase/test/run.sh` og [tests/e2e/README.md](tests/e2e/README.md). Brug en særskilt lokal testdatabase.
