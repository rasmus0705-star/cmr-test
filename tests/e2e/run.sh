#!/usr/bin/env bash
# Ende-til-ende-test af chauffør-API, PDF, dispo.html og assign.html i headless Chrome.
# Kræver: Node 18+, Python 3 + playwright (pip install playwright && playwright install chromium), psql og en TOM testdatabase.
# Brug:  PGHOST=localhost PGUSER=postgres PGDATABASE=cmr_e2e ./tests/e2e/run.sh
# ADVARSEL: databasen i PGDATABASE nulstilles (schema public slettes). Peg aldrig på Supabase-projektet.
set -euo pipefail
cd "$(dirname "$0")"; ROOT=../..
[ -d node_modules ] || npm install --no-audit --no-fund
P="psql -v ON_ERROR_STOP=1 -q"
node -e "
const fs=require('fs');const {parseDiver}=require('$ROOT/parser/diverParser');
for(const n of ['trip1','trip2','trip3']){const raw=fs.readFileSync('$ROOT/parser/fixtures/'+n+'.txt','utf8');const [h,...r]=raw.split('\n\n');
fs.writeFileSync('out-'+n+'.json',JSON.stringify(parseDiver(h.replace(/^Subject:\s*/,''),r.join('\n\n'))));}"
$P -c "drop schema if exists public cascade; create schema public; grant all on schema public to current_user;"
$P -f $ROOT/supabase/test/stubs.sql
$P -c "grant usage on schema public to anon, authenticated, service_role"
$P -f $ROOT/supabase/schema.sql
$P -f $ROOT/supabase/storage.sql
$P -v trip1="$(cat out-trip1.json)" -v trip2="$(cat out-trip2.json)" -v trip3="$(cat out-trip3.json)" -f seed.sql >/dev/null
rm -f out-trip*.json

rm -rf site && mkdir site
cp "$ROOT"/{index.html,dispo.html,assign.html,manifest.webmanifest,sw.js,icon-192.png,icon-512.png,apple-touch-icon.png} site/
cp -r "$ROOT/js" site/
echo "window.CMR_CONFIG = { SUPABASE_URL: 'http://127.0.0.1:9998', SUPABASE_ANON_KEY: 'sb_publishable_test', APP_URL: 'http://127.0.0.1:8080/', BUCKET: 'cmr' };" > site/config.js
echo '<!doctype html><meta charset="utf-8"><script src="config.js"></script><script src="js/cmr-api.js"></script><script src="js/cmr-pdf.js"></script><body>driver test</body>' > site/driver-test.html

mkdir -p out; node webmock.mjs > out/webmock.log 2>&1 & MOCK=$!
(cd site && exec python3 -m http.server 8080 > ../out/http.log 2>&1) & HTTP=$!
trap 'kill $MOCK $HTTP 2>/dev/null' EXIT
sleep 1
python3 test_driver.py
python3 test_dispo.py
echo "Skærmbilleder: tests/e2e/out/"
