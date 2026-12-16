-- Repair the storage alias in an existing isolated CMR v1.2 pilot.
begin;
set local lock_timeout = '2s';

do $fix$
declare
  definition text;
  previous constant text := 'storage.objects o where o.bucket_id=''cmr-pilot'' and o.name=f.path';
  replacement constant text := 'storage.objects as stored_object where stored_object.bucket_id=''cmr-pilot'' and stored_object.name=f.path';
begin
  if to_regclass('cmr_pilot.orgs') is null then
    raise exception 'Expected the isolated CMR v1.2 pilot';
  end if;

  definition := pg_get_functiondef('cmr_pilot.submit_cmr(text,uuid,text,text[],text[],text,text,text,uuid)'::regprocedure);
  if strpos(definition, replacement) > 0 then return; end if;
  if strpos(definition, previous) = 0 then
    raise exception 'Unexpected pilot submit_cmr function';
  end if;

  execute replace(definition, previous, replacement);
end
$fix$;

commit;
