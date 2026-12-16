-- Integration for the shared CMR pilot. Run after pilot-access.sql.
begin;
set local lock_timeout = '2s';

create unique index if not exists cmr_pilot_one_shot_claim
  on cmr_pilot.trip_log (trip_id) where action = 'pilot_mail_claimed';

create unique index if not exists cmr_pilot_shipment_mail_claim
  on cmr_pilot.trip_log (trip_id, (details ->> 'loading_ref'))
  where action = 'pilot_mail_shipment_claimed';

create or replace function cmr_pilot.keep_order_sender()
returns trigger language plpgsql
set search_path = pg_catalog, cmr_pilot, pg_temp as $$
begin
  new.dispo_email := coalesce(old.dispo_email, new.dispo_email);
  return new;
end $$;

create or replace trigger keep_order_sender
  before update of dispo_email on cmr_pilot.trips
  for each row execute function cmr_pilot.keep_order_sender();

create or replace function cmr_pilot.cmr_to_order_sender()
returns trigger language plpgsql
set search_path = pg_catalog, cmr_pilot, pg_temp as $$
declare sender text;
begin
  select t.dispo_email into sender
    from cmr_pilot.shipments s join cmr_pilot.trips t on t.id=s.trip_id
   where s.id=new.shipment_id;
  if sender is null then raise exception 'Ordren mangler en afsenderadresse'; end if;
  new.recipients := array[sender];
  return new;
end $$;

create or replace trigger cmr_to_order_sender
  before insert or update of recipients on cmr_pilot.cmr_docs
  for each row execute function cmr_pilot.cmr_to_order_sender();

revoke all on function cmr_pilot.keep_order_sender(), cmr_pilot.cmr_to_order_sender() from public, anon, authenticated;

create or replace function public.cmr_pilot_worker_rpc(p_action text, p_args jsonb)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, cmr_pilot, pg_temp as $$
declare result jsonb;
begin
  case p_action
  when 'org_for_inbound' then
    return cmr_pilot.org_for_inbound(p_args ->> 'p_address');
  when 'health' then
    return cmr_pilot.health();
  when 'ingest_trip' then
    if p_args ->> 'p_org_id' is not null then
      return cmr_pilot.ingest_trip(p_args -> 'p', p_args ->> 'p_dispo_email',
        p_args ->> 'p_hauler_email', p_args ->> 'p_subject', p_args ->> 'p_body',
        (p_args ->> 'p_org_id')::uuid);
    end if;
    return cmr_pilot.ingest_trip(p_args -> 'p', p_args ->> 'p_dispo_email',
      p_args ->> 'p_hauler_email', p_args ->> 'p_subject', p_args ->> 'p_body');
  when 'queue_who_drives' then
    return to_jsonb(cmr_pilot.queue_who_drives((p_args ->> 'p_trip_id')::uuid, p_args ->> 'p_app_url'));
  when 'driver_name' then
    select to_jsonb(d.name) into result from cmr_pilot.drivers d where d.id = (p_args ->> 'id')::uuid;
    return result;
  when 'ingest_confirmation' then
    if p_args ->> 'org_id' is not null then
      insert into cmr_pilot.mail_outbox(org_id,kind,to_emails,subject,body)
      values ((p_args ->> 'org_id')::uuid, 'ingest_ok', array[p_args ->> 'to'],
        left(p_args ->> 'subject',500), left(p_args ->> 'body',8000));
    else
      insert into cmr_pilot.mail_outbox(kind,to_emails,subject,body)
      values ('ingest_ok', array[p_args ->> 'to'], left(p_args ->> 'subject',500), left(p_args ->> 'body',8000));
    end if;
    return null;
  when 'pending_cmr' then
    return cmr_pilot.pending_cmr(least(10,greatest(1,coalesce((p_args ->> 'p_limit')::int,5))));
  when 'claim_test_cmr' then
    insert into cmr_pilot.trip_log(trip_id,actor,action,details)
    select s.trip_id,'system','pilot_mail_shipment_claimed',
      jsonb_build_object('cmr_id',c.id,'loading_ref',s.loading_ref)
      from cmr_pilot.cmr_docs c
      join cmr_pilot.shipments s on s.id=c.shipment_id
      join cmr_pilot.trips t on t.id=s.trip_id
     where c.id=(p_args ->> 'p_id')::uuid and c.status='pending'
       and c.kind in ('cmr','nosig') and cardinality(c.files)=1
       and t.trip_no=p_args ->> 'trip' and s.loading_ref=p_args ->> 'ref'
       and t.dispo_email=p_args ->> 'recipient'
       and c.recipients=array[p_args ->> 'recipient']
       and not exists (select 1 from cmr_pilot.trip_log l where l.trip_id=s.trip_id and l.action='pilot_mail_claimed')
    on conflict (trip_id, (details ->> 'loading_ref'))
      where action = 'pilot_mail_shipment_claimed' do nothing
    returning 'true'::jsonb into result;
    return coalesce(result,'false'::jsonb);
  when 'mark_cmr_sent' then
    perform cmr_pilot.mark_cmr_sent((p_args ->> 'p_id')::uuid,
      (p_args ->> 'p_ok')::boolean, left(p_args ->> 'p_error',500));
    return null;
  when 'pending_mail' then
    select coalesce(jsonb_agg(m), '[]'::jsonb) into result from cmr_pilot.pending_mail(least(10,greatest(1,coalesce((p_args ->> 'p_limit')::int,5)))) m;
    return result;
  when 'mark_mail_sent' then
    perform cmr_pilot.mark_mail_sent((p_args ->> 'p_id')::bigint,
      (p_args ->> 'p_ok')::boolean, left(p_args ->> 'p_error',500));
    return null;
  when 'queue_digest' then
    return to_jsonb(cmr_pilot.queue_digest(p_args ->> 'p_app_url', p_args ->> 'p_tz'));
  when 'signable_files' then
    select coalesce(jsonb_agg(distinct f.path), '[]'::jsonb) into result
      from cmr_pilot.cmr_docs c cross join lateral unnest(c.files) as f(path)
     where c.status = 'pending' and f.path in (select jsonb_array_elements_text(p_args -> 'paths'));
    return result;
  else
    raise exception 'Unsupported pilot operation' using errcode = '22023';
  end case;
end $$;

revoke all on function public.cmr_pilot_worker_rpc(text, jsonb) from public, anon, authenticated, service_role;
grant execute on function public.cmr_pilot_worker_rpc(text, jsonb) to service_role;
notify pgrst, 'reload schema';
commit;
