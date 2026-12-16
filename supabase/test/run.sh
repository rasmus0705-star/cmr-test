#!/usr/bin/env bash
# Kør databasetest mod en lokal, tom Postgres 15+ (IKKE mod Supabase-projektet).
# Brug: PGURL=postgres://postgres@localhost:5432/cmrtest ./supabase/test/run.sh
# ADVARSEL: schema public i databasen slettes og bygges forfra. Peg aldrig på Supabase-projektet.
set -euo pipefail
cd "$(dirname "$0")"
node -e "
const fs=require('fs');const {parseDiver}=require('../../parser/diverParser');
for(const n of ['trip1','trip2']){const raw=fs.readFileSync('../../parser/fixtures/'+n+'.txt','utf8');const [h,...r]=raw.split('\n\n');
fs.writeFileSync('/tmp/cmr-'+n+'.json',JSON.stringify(parseDiver(h.replace(/^Subject:\s*/,''),r.join('\n\n'))));}"
P="psql $PGURL -v ON_ERROR_STOP=1 -q"
$P -f stubs.sql
$P -c "drop schema if exists public cascade; create schema public; grant usage on schema public to anon, authenticated, service_role; grant all on schema public to current_user;"
for f in ../migrations/*.sql; do $P -f "$f"; done
$P -v trip1="$(cat /tmp/cmr-trip1.json)" -v trip2="$(cat /tmp/cmr-trip2.json)" -f behavior.sql
