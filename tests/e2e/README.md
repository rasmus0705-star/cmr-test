# Ende-til-ende-test (valgfri)

Tester `web/` i headless Chrome mod en lokal Postgres med samme skema som Supabase. `webmock.mjs` efterligner Supabase (RPC som rigtige roller med JWT-claims, Storage og lidt Auth).

```bash
pip install playwright && playwright install chromium
createdb cmr_e2e
PGHOST=localhost PGUSER=postgres PGDATABASE=cmr_e2e ./tests/e2e/run.sh
```

**Advarsel:** `run.sh` sletter `public`-skemaet i databasen. Peg aldrig på Supabase-projektet.

Skærmbilleder lægges i `tests/e2e/out/`.

## Workeren i Cloudflares lokale runtime

`worker-mock.mjs` efterligner Supabase og Brevo for Workeren:

```bash
PGDATABASE=cmr_e2e node tests/e2e/worker-mock.mjs &          # port 9999
cd worker && cat > .dev.vars <<'X'
SUPABASE_URL=http://127.0.0.1:9999
SUPABASE_SERVICE_KEY=sb_secret_test
BREVO_API_KEY=brevo_test
BREVO_API_URL=http://127.0.0.1:9999/brevo
MAIL_MODE=brevo
APP_URL=https://test.github.io/cmr
ALLOWED_SENDERS=dispo@test.dk
X
npx wrangler dev --local --test-scheduled
curl -X POST "http://127.0.0.1:8787/cdn-cgi/handler/email?from=dispo@test.dk&to=cmr-test@beersniffer.dk" --data-binary @test/fixtures/trip2.eml
curl "http://127.0.0.1:8787/cdn-cgi/handler/scheduled?cron=*+*+*+*+*"
curl http://127.0.0.1:9999/calls      # hvad Workeren kaldte
rm .dev.vars
```
