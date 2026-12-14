#!/usr/bin/env bash
# Kør databasetest mod en lokal, tom Postgres 15+ (IKKE mod Supabase-projektet).
# Brug: PGURL=postgres://postgres@localhost:5432/cmrtest ./supabase/test/run.sh
set -euo pipefail
cd "$(dirname "$0")"
node -e "
const fs=require('fs');const {parseDiver}=require('../../parser/diverParser');
for(const n of ['trip1','trip2']){const raw=fs.readFileSync('../../parser/fixtures/'+n+'.txt','utf8');const [h,...r]=raw.split('\n\n');
fs.writeFileSync('/tmp/cmr-'+n+'.json',JSON.stringify(parseDiver(h.replace(/^Subject:\s*/,''),r.join('\n\n'))));}"
P="psql $PGURL -v ON_ERROR_STOP=1 -q"
$P -f stubs.sql
$P -f ../schema.sql
$P -f ../storage.sql
$P -v trip1="$(cat /tmp/cmr-trip1.json)" -v trip2="$(cat /tmp/cmr-trip2.json)" -f behavior.sql
