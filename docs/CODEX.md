# Opgaver til Codex

Kopiér én opgave ad gangen. Opgave 1 og 2 er integreret i dette repository. Opgave 3–5 kræver opsætning af testtjenester.

## Opgave 1 · Læg pakken ind i repoet
> Læg mapperne `parser/`, `supabase/`, `worker/`, `tests/`, `docs/` fra pakken ind i repoet. Kopiér indholdet af `web/` til roden af GitHub Pages-sitet (ved siden af index.html): `config.js`, `js/cmr-api.js`, `js/cmr-pdf.js`, `dispo.html`, `assign.html`. Overskriv ikke PWA'ens egne filer. Tilføj `node_modules/`, `.dev.vars`, `.wrangler/`, `tests/e2e/out/` og `tests/e2e/site/` til `.gitignore`. Kør `node parser/diverParser.test.js` og `cd worker && npm install && npm test`.

## Opgave 2 · Kobl PWA til rigtige data
> Følg `docs/INTEGRATION.md`. Erstat demo-data med `CMR.load()`, scan/send med `CMRPDF.fromImages` + `CMR.submit`, vis udbakken, og ret service workeren, så den kun håndterer GET på eget domæne. Behold demo-data under `?demo=1`. Fjern jsPDF. Hæv VERSION i sw.js. Gå tjeklisten i afsnit 7 igennem.

## Opgave 3 · Supabase
> Følg `docs/OPSAETNING.md` afsnit 1. Kør `supabase/schema.sql` og `supabase/storage.sql` i SQL Editor. Opret dispo-bruger og indsæt den i `dispatchers`. Udfyld `config.js` med URL og publishable key. Secret key må kun ligge som Worker-hemmelighed.

## Opgave 4 · Brevo og Cloudflare
> Følg `docs/OPSAETNING.md` afsnit 2–4. Tilføj Brevos DNS-poster for `cmr.beersniffer.dk` i Cloudflare. Ret `[vars]` i `worker/wrangler.toml`, sæt hemmeligheder med `wrangler secret put`, deploy med `MAIL_MODE = "log"`. Skift Email Routing-reglen for `cmr-test@beersniffer.dk` fra Gmail til Workeren `cmr-worker`. Behold Gmail som bekræftet modtager (bruges af `FORWARD_TO`). Test med `/health` og `POST /ingest` (afsnit 6.1).

## Opgave 5 · Slå mail til og test hele vejen
> Sæt `MAIL_MODE = "brevo"` og deploy. Gå testplanen i `docs/OPSAETNING.md` afsnit 6 igennem og noter, hvad der ikke virker.
