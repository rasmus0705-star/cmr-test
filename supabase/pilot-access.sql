-- Browser access for the shared Rom-sniffer pilot. Run after the private cmr_pilot schema.
begin;
set local lock_timeout = '2s';

do $pilot$
declare
  candidate record;
  rpc_name text;
  arg_values text;
  rpc_definition text;
  target_signature text;
  anonymous_calls text[] := array[
    'get_driver_data','submit_cmr','assign_link_info','assign_by_link','can_upload_cmr'
  ];
  dispatcher_calls text[] := array[
    'is_dispatcher','dispo_me','dispo_overview','dispo_trips','dispo_trip','dispo_drivers',
    'assign_driver','move_shipments','set_stop_date','set_shipment_status','set_trip_recipients',
    'set_trip_lock','new_driver_token','set_driver_active','resend_cmr','save_driver',
    'add_driver_id','remove_driver_id','delete_driver'
  ];
begin
  if not exists (
    select 1 from pg_catalog.pg_namespace
     where nspname = 'cmr_pilot'
       and pg_catalog.obj_description(oid, 'pg_namespace') = 'CMR v1.1 pilot; isolated from existing project applications'
  ) then raise exception 'Expected private CMR pilot schema'; end if;

  if to_regprocedure('cmr_pilot.my_org()') is not null then
    dispatcher_calls := dispatcher_calls || array[
      'can_read_cmr_file','dispo_select_org','dispo_settings','save_settings',
      'dispo_members','save_member','remove_member','dispo_usage'
    ];
  end if;

  foreach rpc_name in array anonymous_calls || dispatcher_calls loop
    select p.oid, p.pronargs, p.provolatile, p.proargtypes into strict candidate
      from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'cmr_pilot' and p.proname = rpc_name;
    select coalesce(string_agg('$' || n, ', '), '') into arg_values
      from pg_catalog.generate_series(1, candidate.pronargs::int) as n;
    rpc_definition := format(
      'create or replace function public.%I(%s) returns %s language sql %s security definer '
      'set search_path = pg_catalog, cmr_pilot, pg_temp as %L',
      'cmr_pilot_' || rpc_name,
      pg_catalog.pg_get_function_arguments(candidate.oid),
      pg_catalog.pg_get_function_result(candidate.oid),
      case candidate.provolatile when 's' then 'stable' when 'i' then 'immutable' else 'volatile' end,
      format('select cmr_pilot.%I(%s)', rpc_name, arg_values)
    );
    target_signature := format('public.%I(%s)', 'cmr_pilot_' || rpc_name,
      pg_catalog.oidvectortypes(candidate.proargtypes));
    if pg_catalog.to_regprocedure(target_signature) is not null and
       pg_catalog.obj_description(pg_catalog.to_regprocedure(target_signature), 'pg_proc') is distinct from 'CMR pilot API bridge' then
      raise exception 'Name already in use: %', target_signature;
    end if;
    execute rpc_definition;
    execute format('comment on function %s is %L', target_signature, 'CMR pilot API bridge');
    execute format('revoke all on function %s from public, anon, authenticated, service_role', target_signature);
    execute format('grant execute on function %s to authenticated%s', target_signature,
      case when rpc_name = any(anonymous_calls) then ', anon' else '' end);
  end loop;
end
$pilot$;

insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('cmr-pilot', 'cmr-pilot', false, 10485760, array['application/pdf','image/jpeg'])
on conflict (id) do nothing;

do $bucket$
begin
  if not exists (select 1 from storage.buckets where id = 'cmr-pilot' and not public) then
    raise exception 'Expected a private CMR bucket';
  end if;
end
$bucket$;

drop policy if exists "CMR pilot upload" on storage.objects;
create policy "CMR pilot upload" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'cmr-pilot'
    and array_length(storage.foldername(name),1) = 2
    and public.cmr_pilot_can_upload_cmr((storage.foldername(name))[1], (storage.foldername(name))[2]));

drop policy if exists "CMR pilot dispatcher read" on storage.objects;
do $read_policy$
begin
  if to_regprocedure('public.cmr_pilot_can_read_cmr_file(text)') is not null then
    create policy "CMR pilot dispatcher read" on storage.objects for select to authenticated
      using (bucket_id = 'cmr-pilot' and public.cmr_pilot_can_read_cmr_file(name));
  else
    create policy "CMR pilot dispatcher read" on storage.objects for select to authenticated
      using (bucket_id = 'cmr-pilot' and public.cmr_pilot_is_dispatcher());
  end if;
end
$read_policy$;

notify pgrst, 'reload schema';
commit;
