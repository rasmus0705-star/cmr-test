import { readFileSync } from 'node:fs';

const read = path => readFileSync(new URL(path, import.meta.url), 'utf8').replace(/\r\n/g, '\n');
let source = read('migrations/20261215000000_v1_2_orgs_usage.sql');
const policy = /drop policy if exists "cmr: dispo læser" on storage\.objects;\s*create policy "cmr: dispo læser" on storage\.objects\s*for select to authenticated\s*using \(bucket_id = 'cmr' and public\.can_read_cmr_file\(name\)\);/;
if (!policy.test(source)) throw new Error('Expected dedicated-installation Storage policy');
source = source
  .replace(policy, '-- The pilot Storage policy is installed by pilot-access.sql below.')
  .replaceAll('set search_path = public, extensions', 'set search_path = pg_catalog, cmr_pilot, extensions, pg_temp')
  .replaceAll('set search_path = public', 'set search_path = pg_catalog, cmr_pilot, extensions, pg_temp')
  .replace("n.nspname = 'public'", "n.nspname = 'cmr_pilot'")
  .replaceAll("o.bucket_id = 'cmr'", "o.bucket_id = 'cmr-pilot'");
const originalFileCheck = "if exists (select 1 from unnest(p_files) f where f not like p_token || '/%') then raise exception 'Ugyldig filsti'; end if;";
if (!source.includes(originalFileCheck)) throw new Error('Expected file validation in the dedicated migration');
source = source.replace(originalFileCheck, `if exists (
    select 1 from unnest(p_files) as f(path)
     where f.path is null or split_part(f.path, '/', 1) <> p_token
       or split_part(f.path, '/', 2) <> p_shipment_id::text
       or not exists (select 1 from storage.objects as stored_object where stored_object.bucket_id='cmr-pilot' and stored_object.name=f.path)
  ) then raise exception 'Ugyldig filsti'; end if;`);

const inside = script => script.replace(/^begin;\n/m, '').replace(/\ncommit;\s*$/, '\n');
const guard = `begin;
set local search_path = cmr_pilot, pg_catalog, extensions, pg_temp;
set local lock_timeout = '2s';
do $pilot_guard$
begin
  if (select obj_description(oid, 'pg_namespace') from pg_namespace where nspname='cmr_pilot')
     is distinct from 'CMR v1.1 pilot; isolated from existing project applications'
  then raise exception 'Expected the isolated CMR pilot schema'; end if;
  if to_regclass('cmr_pilot.orgs') is not null then raise exception 'CMR pilot is already on v1.2'; end if;
end $pilot_guard$;
`;
process.stdout.write(guard + source + '\n' +
  inside(read('pilot-access.sql')) + inside(read('pilot-mail.sql')) + '\ncommit;\n');
