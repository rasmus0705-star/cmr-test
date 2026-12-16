#!/usr/bin/env bash
# Kører de migreringer i supabase/migrations/, der ikke er kørt endnu, i rækkefølge. Husker dem i tabellen cmr_migrations.
#
#   DATABASE_URL='postgresql://postgres:<kode>@db.<projekt>.supabase.co:5432/postgres' ./supabase/migrate.sh
#
# Har du allerede kørt v1.1 (schema.sql + storage.sql) i hånden, så markér dem som kørt første gang:
#   BASELINE=20261214000100 DATABASE_URL=… ./supabase/migrate.sh
#
# Alternativ: Supabase CLI (`supabase link` + `supabase db push`) læser samme mappe.
set -euo pipefail
cd "$(dirname "$0")/migrations"
: "${DATABASE_URL:?Sæt DATABASE_URL (Supabase: Project Settings → Database → Connection string)}"
P="psql $DATABASE_URL -v ON_ERROR_STOP=1 -q -At"
$P -c "create table if not exists public.cmr_migrations (version text primary key, name text, applied_at timestamptz not null default now());
       alter table public.cmr_migrations enable row level security;"
for f in *.sql; do
  v="${f%%_*}"
  if [ -n "$($P -c "select 1 from public.cmr_migrations where version = '$v'")" ]; then continue; fi
  if [ -n "${BASELINE:-}" ] && [[ "$v" < "$BASELINE" || "$v" == "$BASELINE" ]]; then
    echo "markeret som kørt: $f"
  else
    echo "kører: $f"
    $P -1 -f "$f"
  fi
  $P -c "insert into public.cmr_migrations (version, name) values ('$v', '$f')"
done
echo "Databasen er opdateret."
