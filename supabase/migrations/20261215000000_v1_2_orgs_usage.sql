-- =====================================================================
-- CMR-app · v1.2 · Firmaer, indstillinger, forbrug og overvågning
-- Kører oven på v1.1 (20261214000000 + 20261214000100). Eksisterende data flyttes til firmaet "standard".
-- Kør kun én gang (via `supabase db push` eller supabase/migrate.sh). Gamle migreringer må ikke køres igen bagefter.
-- =====================================================================

-- ---------- Firmaer --------------------------------------------------

create table if not exists orgs (
  id                 uuid primary key default gen_random_uuid(),
  slug               text not null unique check (slug ~ '^[a-z0-9-]+$'),
  name               text not null,
  active             boolean not null default true,
  inbound_address    text unique check (inbound_address = lower(inbound_address)),  -- rutemails til denne adresse hører til firmaet
  allowed_senders    text[] not null default '{}',   -- mails eller @domæne, der må sende rutemails
  cc_recipients      text[] not null default '{}',   -- får altid kopi af CMR (fx arkiv-postkasse)
  mail_from_name     text,                           -- afsendernavn på mails
  reply_to           text,                           -- svar på systembeskeder
  confirm_ingest     boolean not null default true,  -- kvittering til dispo for hver rutemail
  digest_enabled     boolean not null default true,  -- daglig oversigt kl. 07:30
  prev_driver_days   int not null default 7  check (prev_driver_days between 0 and 60),
  file_days          int not null default 30 check (file_days between 1 and 3650),
  trip_days          int not null default 90 check (trip_days between 7 and 3650),
  raw_days           int not null default 7  check (raw_days between 1 and 365),
  driver_days        int not null default 90 check (driver_days between 7 and 3650),
  alert_emails       text[] not null default '{}',   -- tom = firmaets admins
  alert_quiet_hours  int not null default 24 check (alert_quiet_hours between 2 and 336),
  last_mail_at       timestamptz,                    -- seneste rutemail (til alarm)
  unit_price         numeric(10,2),                  -- pris pr. sending med sendt CMR (null = ingen afregning)
  free_units         int not null default 0,         -- gratis sendinger pr. måned
  currency           text not null default 'DKK',
  created_at         timestamptz not null default now()
);

insert into orgs (slug, name) select 'standard', 'Standard' where not exists (select 1 from orgs);

-- Disponenter hører til et firma og har en rolle
alter table dispatchers add column if not exists org_id uuid references orgs(id) on delete cascade;
alter table dispatchers add column if not exists role text not null default 'dispatcher';
alter table dispatchers drop constraint if exists dispatchers_role_check;
alter table dispatchers add constraint dispatchers_role_check check (role in ('admin','dispatcher'));
update dispatchers set org_id = (select id from orgs order by created_at limit 1), role = 'admin' where org_id is null;
alter table dispatchers alter column org_id set not null;
do $$ begin
  if exists (select 1 from pg_constraint c where c.conname = 'dispatchers_pkey' and c.conrelid = 'dispatchers'::regclass
              and array_length(c.conkey, 1) = 1) then
    alter table dispatchers drop constraint dispatchers_pkey;
    alter table dispatchers add primary key (org_id, email);
  end if;
end $$;

create table if not exists dispatcher_prefs (          -- valgt firma for disponenter i flere firmaer
  email       text primary key,
  current_org uuid references orgs(id) on delete set null
);

alter table drivers add column if not exists org_id uuid references orgs(id) on delete cascade;
update drivers set org_id = (select id from orgs order by created_at limit 1) where org_id is null;
alter table drivers alter column org_id set not null;
create index if not exists drivers_org_idx on drivers (org_id);

alter table trips add column if not exists org_id uuid references orgs(id) on delete cascade;
update trips set org_id = (select id from orgs order by created_at limit 1) where org_id is null;
alter table trips alter column org_id set not null;
alter table trips drop constraint if exists trips_trip_no_key;                -- turnr. er kun unikt inden for firmaet
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'trips_org_trip_no_key') then
    alter table trips add constraint trips_org_trip_no_key unique (org_id, trip_no);
  end if;
end $$;

alter table mail_outbox add column if not exists org_id uuid references orgs(id) on delete cascade;
update mail_outbox m set org_id = (select id from orgs order by created_at limit 1) where org_id is null;

create index if not exists cmr_docs_files_gin on cmr_docs using gin (files);

-- ---------- Forbrug (grundlag for afregning) ---------------------------
-- Ingen fremmednøgle til ture: tællingen skal overleve sletning efter GDPR-fristerne.

create table if not exists usage_events (
  id          bigint generated always as identity primary key,
  org_id      uuid not null references orgs(id) on delete cascade,
  at          timestamptz not null default now(),
  kind        text not null check (kind in ('trip','shipment_done','shipment_closed','cmr_mail','mail')),
  trip_no     text,
  ref         text,
  shipment_id uuid
);
create unique index if not exists usage_shipment_done_uq on usage_events (shipment_id) where kind = 'shipment_done';
create index if not exists usage_org_at_idx on usage_events (org_id, at);

create or replace view usage_monthly as
select o.id as org_id, o.name as org_name,
       to_char(u.at at time zone 'Europe/Copenhagen', 'YYYY-MM') as month,
       count(*) filter (where u.kind = 'trip')            as trips,
       count(*) filter (where u.kind = 'shipment_done')   as shipments_done,
       count(*) filter (where u.kind = 'shipment_closed') as shipments_closed,
       count(*) filter (where u.kind = 'cmr_mail')        as cmr_mails,
       count(*) filter (where u.kind = 'mail')            as system_mails,
       greatest(0, count(*) filter (where u.kind = 'shipment_done') - o.free_units) as billable,
       case when o.unit_price is not null
            then greatest(0, count(*) filter (where u.kind = 'shipment_done') - o.free_units) * o.unit_price end as amount,
       o.currency
from usage_events u join orgs o on o.id = u.org_id
group by o.id, o.name, o.free_units, o.unit_price, o.currency, 3;

-- ---------- Adgang pr. firma -------------------------------------------

create or replace function my_org() returns uuid
language sql stable security definer set search_path = public as $$
  with me as (select lower(coalesce(auth.jwt() ->> 'email', '')) as email)
  select coalesce(
    (select d.org_id from me
       join dispatcher_prefs p on p.email = me.email
       join dispatchers d on d.email = p.email and d.org_id = p.current_org
       join orgs o on o.id = d.org_id and o.active),
    (select d.org_id from me
       join dispatchers d on d.email = me.email
       join orgs o on o.id = d.org_id and o.active
      order by o.name, o.id limit 1));
$$;

create or replace function is_dispatcher() returns boolean
language sql stable security definer set search_path = public as $$ select my_org() is not null $$;

create or replace function is_org_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from dispatchers where org_id = my_org() and email = lower(auth.jwt() ->> 'email') and role = 'admin')
$$;

create or replace function _require_admin() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_org_admin() then raise exception 'Kun administratorer' using errcode = '42501'; end if;
end $$;

create or replace function _check_trip(p_trip_id uuid) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_dispatcher();
  if not exists (select 1 from trips where id = p_trip_id and org_id = my_org()) then raise exception 'Turen findes ikke'; end if;
end $$;

create or replace function _check_driver(p_driver_id uuid) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_dispatcher();
  if not exists (select 1 from drivers where id = p_driver_id and org_id = my_org()) then raise exception 'Chaufføren findes ikke'; end if;
end $$;

-- Dispo må kun åbne CMR-filer fra eget firma
create or replace function can_read_cmr_file(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from cmr_docs c join shipments s on s.id = c.shipment_id join trips t on t.id = s.trip_id
                  where c.files @> array[p_name] and t.org_id = my_org());
$$;

alter table orgs             enable row level security;
alter table dispatcher_prefs enable row level security;
alter table usage_events     enable row level security;

-- Disponenter må kun læse eget firmas data direkte. Alle ændringer går gennem funktionerne herunder.
do $$
declare t text;
begin
  foreach t in array array['orgs','dispatchers','dispatcher_prefs','drivers','driver_ids','driver_contacts','trips','stops',
                           'shipments','cmr_docs','trip_log','usage_events'] loop
    execute format('drop policy if exists dispo_all on %I', t);
    execute format('drop policy if exists org_read on %I', t);
  end loop;
end $$;
create policy org_read on orgs            for select to authenticated using (id = (select my_org()));
create policy org_read on dispatchers     for select to authenticated using (org_id = (select my_org()));
create policy org_read on dispatcher_prefs for select to authenticated using (email = lower(auth.jwt() ->> 'email'));
create policy org_read on drivers         for select to authenticated using (org_id = (select my_org()));
create policy org_read on driver_ids      for select to authenticated
  using (exists (select 1 from drivers d where d.id = driver_id and d.org_id = (select my_org())));
create policy org_read on driver_contacts for select to authenticated
  using (exists (select 1 from drivers d where d.id = driver_id and d.org_id = (select my_org())));
create policy org_read on trips           for select to authenticated using (org_id = (select my_org()));
create policy org_read on stops           for select to authenticated
  using (exists (select 1 from trips t where t.id = trip_id and t.org_id = (select my_org())));
create policy org_read on shipments       for select to authenticated
  using (exists (select 1 from trips t where t.id = trip_id and t.org_id = (select my_org())));
create policy org_read on cmr_docs        for select to authenticated
  using (exists (select 1 from shipments s join trips t on t.id = s.trip_id where s.id = shipment_id and t.org_id = (select my_org())));
create policy org_read on trip_log        for select to authenticated
  using (exists (select 1 from trips t where t.id = trip_id and t.org_id = (select my_org())));
create policy org_read on usage_events    for select to authenticated using (org_id = (select my_org()) and (select is_org_admin()));

drop policy if exists "cmr: dispo læser" on storage.objects;
create policy "cmr: dispo læser" on storage.objects
  for select to authenticated
  using (bucket_id = 'cmr' and public.can_read_cmr_file(name));

drop view if exists missing_cmr;
create view missing_cmr with (security_invoker = true) as
select sh.id as shipment_id, tr.id as trip_id, tr.org_id, tr.trip_no, tr.truck, tr.dispo_email, tr.locked,
       coalesce(sh.driver_id, tr.driver_id) as driver_id,
       dr.name as driver_name, dr.hauler_name,
       st.seq as stop_seq, st.name as stop_name, st.city as stop_city,
       st.delivery_date, st.date_estimated,
       sh.loading_ref, sh.pickup_city, sh.status,
       greatest(0, current_date - st.delivery_date) as days_late
from shipments sh
join trips tr        on tr.id = sh.trip_id
left join stops st   on st.id = sh.stop_id
left join drivers dr on dr.id = coalesce(sh.driver_id, tr.driver_id)
where sh.status in ('missing','queued');

-- ---------- Interne hjælpere ------------------------------------------

create or replace function _usage(p_org uuid, p_kind text, p_trip_no text default null, p_ref text default null, p_shipment uuid default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_kind = 'shipment_done' then
    insert into usage_events (org_id, kind, trip_no, ref, shipment_id) values (p_org, p_kind, p_trip_no, p_ref, p_shipment)
    on conflict (shipment_id) where kind = 'shipment_done' do nothing;     -- én sending tælles kun én gang
  else
    insert into usage_events (org_id, kind, trip_no, ref, shipment_id) values (p_org, p_kind, p_trip_no, p_ref, p_shipment);
  end if;
end $$;

create or replace function _notify_haulers(p_trip uuid, p_from uuid, p_to uuid, p_what text)
returns void language plpgsql security definer set search_path = public as $$
declare v_no text; v_org uuid; v_to text[]; v_from text; v_new text;
begin
  select trip_no, org_id into v_no, v_org from trips where id = p_trip;
  select name into v_from from drivers where id = p_from;
  select name into v_new from drivers where id = p_to;
  select array_agg(distinct lower(hauler_email)) into v_to
    from drivers where id in (p_from, p_to) and coalesce(hauler_email, '') like '%@%';
  if coalesce(array_length(v_to, 1), 0) > 0 then
    insert into mail_outbox (org_id, kind, to_emails, subject, body)
    values (v_org, 'reassigned', v_to, 'Tur ' || v_no || ': ændret chauffør',
            p_what || E'\n\nTur: ' || v_no || E'\nFra: ' || coalesce(v_from, '(ingen)') || E'\nTil: ' || coalesce(v_new, '(ingen)') ||
            E'\n\nÆndringen er lavet af disponenten i CMR-appen.');
  end if;
end $$;

create or replace function _assign(p_trip_id uuid, p_driver_id uuid, p_actor text, p_reason text default null, p_lock boolean default true)
returns void language plpgsql security definer set search_path = public as $$
declare v_old uuid; v_status text; v_truck text; v_org uuid;
begin
  select driver_id, assign_status, norm_id(truck), org_id into v_old, v_status, v_truck, v_org from trips where id = p_trip_id for update;
  if not found then raise exception 'Turen findes ikke'; end if;
  if p_driver_id is not null and not exists (select 1 from drivers where id = p_driver_id and org_id = v_org and active) then
    raise exception 'Ukendt chauffør';
  end if;

  update trips
     set driver_id = p_driver_id,
         prev_driver_id = case when v_old is distinct from p_driver_id then v_old else prev_driver_id end,
         reassigned_at  = case when v_old is distinct from p_driver_id then now() else reassigned_at end,
         assign_status = case when p_driver_id is null then 'unassigned' else 'manual' end,
         locked = p_lock,
         updated_at = now()
   where id = p_trip_id;

  if v_status = 'unassigned' and p_driver_id is not null and v_truck <> '' then
    delete from driver_ids di using drivers d
     where di.driver_id = d.id and d.org_id = v_org and di.id_norm = v_truck and di.source = 'learned' and di.driver_id <> p_driver_id;
    insert into driver_ids (driver_id, id_norm, kind, source, last_seen)
    values (p_driver_id, v_truck, 'truck', 'learned', now())
    on conflict (driver_id, id_norm) do update set last_seen = now();
  end if;

  perform _log(p_trip_id, p_actor, 'assigned',
               jsonb_build_object('from', v_old, 'to', p_driver_id, 'reason', p_reason, 'locked', p_lock,
                                  'learned', v_status = 'unassigned' and v_truck <> ''));
  if v_old is not null and v_old is distinct from p_driver_id then
    perform _notify_haulers(p_trip_id, v_old, p_driver_id, 'Hele turen er flyttet til en anden chauffør.' ||
            coalesce(E'\nÅrsag: ' || p_reason, ''));
  end if;
end $$;

-- ---------- Indlæs rutemail (Workeren) -----------------------------------

drop function if exists ingest_trip(jsonb, text, text, text, text);
create or replace function ingest_trip(p jsonb, p_dispo_email text default null, p_hauler_email text default null,
                                       p_subject text default null, p_body text default null, p_org_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_org     uuid := p_org_id;
  v_trip    trips%rowtype;
  v_created boolean;
  v_stop    jsonb;
  v_ship    jsonb;
  v_keys    text[] := '{}';
  v_driver  uuid;
  v_ids     uuid[];
  v_new_ids text[];
begin
  if coalesce(p ->> 'tripNo', '') = '' then raise exception 'tripNo mangler'; end if;
  if v_org is null then                                   -- én installation med ét firma
    if (select count(*) from orgs where active) = 1 then select id into v_org from orgs where active;
    else raise exception 'Ukendt firma'; end if;
  end if;
  if not exists (select 1 from orgs where id = v_org and active) then raise exception 'Ukendt firma'; end if;
  update orgs set last_mail_at = now() where id = v_org;

  v_new_ids := coalesce(array(select jsonb_array_elements_text(p #> '{vehicles,ids}')), '{}');
  select * into v_trip from trips where org_id = v_org and trip_no = p ->> 'tripNo';
  v_created := not found;

  if not v_created and v_trip.locked then
    perform _log(v_trip.id, 'system', 'mail_ignored_locked',
                 jsonb_build_object('vehicle_ids', v_new_ids, 'changed', v_new_ids is distinct from v_trip.vehicle_ids));
    if v_new_ids is distinct from v_trip.vehicle_ids and coalesce(v_trip.dispo_email, p_dispo_email) is not null then
      insert into mail_outbox (org_id, kind, to_emails, subject, body)
      values (v_org, 'locked_changed', array[lower(coalesce(v_trip.dispo_email, p_dispo_email))],
              'Tur ' || v_trip.trip_no || ' er låst – ny rutemail med andet reg.nr.',
              'Der er kommet en ny rutemail for tur ' || v_trip.trip_no || ', men turen er låst, fordi den er rettet manuelt.' ||
              E'\n\nReg.nr. i turen: ' || array_to_string(v_trip.vehicle_ids, ', ') ||
              E'\nReg.nr. i den nye mail: ' || array_to_string(v_new_ids, ', ') ||
              E'\n\nÅbn turen i dispo-siden og lås den op, hvis den nye mail skal gælde.');
    end if;
    return jsonb_build_object('trip_id', v_trip.id, 'trip_no', v_trip.trip_no, 'org_id', v_org, 'created', false, 'locked', true,
                              'driver_id', v_trip.driver_id, 'assign_status', v_trip.assign_status,
                              'link_token', v_trip.link_token, 'asked_at', v_trip.asked_at);
  end if;

  insert into trips (org_id, trip_no, truck, trailer, other_id, vehicle_ids, km, dispo_email, hauler_email, raw_subject, raw_body, warnings)
  values (v_org, p ->> 'tripNo', p #>> '{vehicles,truck}', p #>> '{vehicles,trailer}', p #>> '{vehicles,other}',
          v_new_ids, (p ->> 'km')::int, lower(p_dispo_email), lower(p_hauler_email), p_subject, p_body,
          coalesce(array(select jsonb_array_elements_text(p -> 'warnings')), '{}'))
  on conflict (org_id, trip_no) do update set
     truck = excluded.truck, trailer = excluded.trailer, other_id = excluded.other_id,
     vehicle_ids = excluded.vehicle_ids, km = excluded.km,
     dispo_email = coalesce(trips.dispo_email, excluded.dispo_email),
     hauler_email = coalesce(excluded.hauler_email, trips.hauler_email),
     raw_subject = excluded.raw_subject, raw_body = excluded.raw_body,
     warnings = excluded.warnings, updated_at = now()
  returning * into v_trip;

  for v_stop in select * from jsonb_array_elements(coalesce(p -> 'stops', '[]'::jsonb)) loop
    insert into stops (trip_id, seq, name, street, postal, city, country, delivery_date, date_estimated, time_from, time_to, mark, comment)
    values (v_trip.id, (v_stop ->> 'seq')::int, v_stop ->> 'name', v_stop ->> 'street', v_stop ->> 'postal',
            v_stop #>> '{place,city}', v_stop #>> '{place,country}', (v_stop ->> 'date')::date,
            coalesce((v_stop ->> 'dateEstimated')::boolean, false), (v_stop ->> 'from')::time, (v_stop ->> 'to')::time,
            nullif(v_stop ->> 'mark', ''), nullif(v_stop ->> 'comment', ''))
    on conflict (trip_id, seq) do update set
       name = excluded.name, street = excluded.street, postal = excluded.postal, city = excluded.city,
       country = excluded.country, delivery_date = excluded.delivery_date, date_estimated = excluded.date_estimated,
       time_from = excluded.time_from, time_to = excluded.time_to, mark = excluded.mark, comment = excluded.comment;
  end loop;
  delete from stops where trip_id = v_trip.id and seq > jsonb_array_length(coalesce(p -> 'stops', '[]'::jsonb));

  for v_ship in select * from jsonb_array_elements(coalesce(p -> 'shipments', '[]'::jsonb)) loop
    v_keys := v_keys || (v_ship ->> 'key');
    insert into shipments (trip_id, stop_id, ship_key, loading_ref, pickup_name, pickup_city, loaded_date, goods, dest)
    values (v_trip.id,
            (select s.id from stops s where s.trip_id = v_trip.id and s.seq = (v_ship ->> 'stopSeq')::int),
            v_ship ->> 'key', v_ship ->> 'loadingRef', v_ship #>> '{pickup,name}', v_ship #>> '{pickup,city}',
            (v_ship #>> '{pickup,date}')::date, v_ship -> 'goods', v_ship ->> 'dest')
    on conflict (trip_id, ship_key) do update set
       stop_id = excluded.stop_id, loading_ref = excluded.loading_ref, pickup_name = excluded.pickup_name,
       pickup_city = excluded.pickup_city, loaded_date = excluded.loaded_date, goods = excluded.goods, dest = excluded.dest,
       status = case when shipments.status = 'cancelled' then 'missing' else shipments.status end;
  end loop;
  update shipments set status = 'cancelled'
   where trip_id = v_trip.id and status = 'missing' and not (ship_key = any (v_keys));

  -- Chauffør ud fra reg.nr. – kun blandt firmaets egne chauffører
  select array_agg(distinct d.driver_id) into v_ids
    from driver_ids d join drivers r on r.id = d.driver_id and r.active and r.org_id = v_org
   where d.id_norm = norm_id(v_trip.truck) and norm_id(v_trip.truck) <> '';
  if coalesce(array_length(v_ids, 1), 0) <> 1 then
    select array_agg(distinct d.driver_id) into v_ids
      from driver_ids d join drivers r on r.id = d.driver_id and r.active and r.org_id = v_org
     where d.id_norm = any (v_trip.vehicle_ids);
  end if;
  v_driver := case when coalesce(array_length(v_ids, 1), 0) = 1 then v_ids[1] end;

  update trips set
     prev_driver_id = case when driver_id is distinct from v_driver and driver_id is not null then driver_id else prev_driver_id end,
     reassigned_at  = case when driver_id is distinct from v_driver and driver_id is not null then now() else reassigned_at end,
     driver_id = v_driver,
     assign_status = case when v_driver is null then 'unassigned' else 'auto' end
   where id = v_trip.id;
  if v_driver is not null then
    update driver_ids set last_seen = now() where driver_id = v_driver and id_norm = any (v_trip.vehicle_ids);
  end if;

  if v_created then perform _usage(v_org, 'trip', v_trip.trip_no); end if;
  perform _log(v_trip.id, 'system', case when v_created then 'created' else 'updated' end,
               jsonb_build_object('vehicle_ids', v_trip.vehicle_ids, 'driver_id', v_driver,
                                  'shipments', jsonb_array_length(coalesce(p -> 'shipments', '[]'::jsonb)),
                                  'warnings', p -> 'warnings'));

  return jsonb_build_object(
    'trip_id', v_trip.id, 'trip_no', v_trip.trip_no, 'org_id', v_org, 'created', v_created, 'locked', false,
    'driver_id', v_driver, 'assign_status', case when v_driver is null then 'unassigned' else 'auto' end,
    'link_token', v_trip.link_token, 'asked_at', v_trip.asked_at,
    'shipments', (select count(*) from shipments where trip_id = v_trip.id and status <> 'cancelled'));
end $$;

-- Hvilket firma ejer en indgående adresse? (Workeren)
create or replace function org_for_inbound(p_address text) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(x) from (
    select id, slug, name, allowed_senders as "allowedSenders", confirm_ingest as "confirmIngest"
      from orgs where active and inbound_address = lower(trim(p_address))
    union all
    select id, slug, name, allowed_senders, confirm_ingest                -- én installation uden opsat adresse
      from orgs where active and inbound_address is null and (select count(*) from orgs where active) = 1
    limit 1) x;
$$;

-- ---------- Chaufføren (anon + token) ----------------------------------

create or replace function get_driver_data(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_d drivers%rowtype;
begin
  select * into v_d from drivers where token = p_token and active;
  if not found then raise exception 'Ugyldigt link' using errcode = '28000'; end if;

  return jsonb_build_object(
    'org', (select jsonb_build_object('name', name) from orgs where id = v_d.org_id),
    'driver', jsonb_build_object('id', v_d.id, 'name', v_d.name, 'lang', v_d.lang, 'hauler', v_d.hauler_name),
    'vehicleIds', coalesce((select jsonb_agg(jsonb_build_object('id', id_norm, 'kind', kind) order by kind)
                              from driver_ids where driver_id = v_d.id), '[]'::jsonb),
    'contacts', coalesce((select jsonb_agg(jsonb_build_object('email', email, 'name', name) order by email)
                            from driver_contacts where driver_id = v_d.id), '[]'::jsonb),
    'trips', coalesce((
      select jsonb_agg(q.t order by q.first_date nulls last)
      from (
        select (select min(delivery_date) from stops where trip_id = tr.id) as first_date,
               jsonb_build_object(
                 'id', tr.id, 'tripNo', tr.trip_no, 'truck', tr.truck, 'trailer', tr.trailer, 'km', tr.km,
                 'dispoEmail', tr.dispo_email,
                 'recipients', to_jsonb(coalesce(tr.cmr_recipients, array_remove(array[tr.dispo_email], null))),
                 'stops', coalesce((select jsonb_agg(jsonb_build_object(
                             'id', s.id, 'seq', s.seq, 'name', s.name, 'street', s.street, 'postal', s.postal,
                             'city', s.city, 'date', s.delivery_date, 'dateEstimated', s.date_estimated,
                             'from', s.time_from, 'to', s.time_to, 'comment', s.comment) order by s.seq)
                           from stops s where s.trip_id = tr.id), '[]'::jsonb),
                 'shipments', coalesce((select jsonb_agg(jsonb_build_object(
                             'id', sh.id, 'stopId', sh.stop_id, 'loadingRef', sh.loading_ref,
                             'pickupName', sh.pickup_name, 'pickupCity', sh.pickup_city, 'goods', sh.goods,
                             'dest', sh.dest, 'status', sh.status,
                             'lastSubmitted', (select max(c.created_at) from cmr_docs c where c.shipment_id = sh.id))
                             order by st2.seq nulls last, sh.ship_key)
                           from shipments sh left join stops st2 on st2.id = sh.stop_id
                          where sh.trip_id = tr.id and sh.status not in ('cancelled')
                            and coalesce(sh.driver_id, tr.driver_id) = v_d.id), '[]'::jsonb)
               ) as t
        from trips tr
        where tr.org_id = v_d.org_id
          and exists (select 1 from shipments x where x.trip_id = tr.id and coalesce(x.driver_id, tr.driver_id) = v_d.id)
          and (exists (select 1 from shipments x where x.trip_id = tr.id and x.status in ('missing','queued')
                         and coalesce(x.driver_id, tr.driver_id) = v_d.id)
               or tr.updated_at > now() - interval '14 days')
      ) q), '[]'::jsonb)
  );
end $$;

create or replace function submit_cmr(p_token text, p_shipment_id uuid, p_kind text, p_files text[], p_recipients text[],
                                      p_reason text default null, p_note text default null, p_gps text default null,
                                      p_client_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_d drivers%rowtype; o orgs%rowtype; v_id uuid; v_e text; v_rcpt text[]; v_all text[]; v_trip uuid; v_ok boolean;
begin
  select * into v_d from drivers where token = p_token and active;
  if not found then raise exception 'Ugyldigt link' using errcode = '28000'; end if;
  select * into o from orgs where id = v_d.org_id;
  if p_client_id is not null then
    select id into v_id from cmr_docs where client_id = p_client_id and driver_id = v_d.id;
    if found then return v_id; end if;
  end if;

  -- Egne sendinger + sendinger flyttet fra chaufføren inden for firmaets frist
  select sh.trip_id,
         coalesce(sh.driver_id, tr.driver_id) = v_d.id
         or (sh.prev_driver_id = v_d.id and sh.moved_at > now() - make_interval(days => o.prev_driver_days))
         or (sh.driver_id is null and tr.prev_driver_id = v_d.id and tr.reassigned_at > now() - make_interval(days => o.prev_driver_days))
    into v_trip, v_ok
    from shipments sh join trips tr on tr.id = sh.trip_id
   where sh.id = p_shipment_id and tr.org_id = v_d.org_id;
  if not coalesce(v_ok, false) then raise exception 'Sendingen hører ikke til chaufføren'; end if;
  if coalesce(array_length(p_files, 1), 0) = 0 then raise exception 'Ingen filer'; end if;
  if exists (select 1 from unnest(p_files) f where f not like p_token || '/%') then raise exception 'Ugyldig filsti'; end if;
  select array_agg(distinct lower(trim(r))) into v_rcpt from unnest(p_recipients) r where trim(r) like '%_@_%._%';
  if coalesce(array_length(v_rcpt, 1), 0) = 0 then raise exception 'Ingen gyldige modtagere'; end if;
  select array_agg(distinct e) into v_all from unnest(v_rcpt || o.cc_recipients) e;     -- firmaets faste kopi-modtagere

  insert into cmr_docs (shipment_id, driver_id, kind, files, recipients, reason, note, gps, client_id)
  values (p_shipment_id, v_d.id, p_kind, p_files, v_all, p_reason, p_note, p_gps, p_client_id)
  returning id into v_id;

  update shipments set status = 'queued' where id = p_shipment_id and status in ('missing','queued');

  foreach v_e in array v_rcpt loop
    insert into driver_contacts (driver_id, email) values (v_d.id, v_e) on conflict do nothing;
  end loop;
  perform _log(v_trip, v_d.name, 'cmr_submitted', jsonb_build_object('shipment_id', p_shipment_id, 'kind', p_kind,
               'pages', array_length(p_files, 1), 'recipients', v_all));
  return v_id;
end $$;

-- ---------- "Hvem kører?"-link ------------------------------------------

create or replace function assign_link_info(p_link_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_t trips%rowtype;
begin
  select * into v_t from trips where link_token = p_link_token;
  if not found then raise exception 'Ugyldigt link'; end if;
  return jsonb_build_object(
    'tripNo', v_t.trip_no, 'truck', v_t.truck, 'assignStatus', v_t.assign_status,
    'org', (select name from orgs where id = v_t.org_id),
    'driverName', (select name from drivers where id = v_t.driver_id),
    'firstStop', (select jsonb_build_object('city', city, 'date', delivery_date) from stops where trip_id = v_t.id order by seq limit 1),
    'drivers', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'hauler', hauler_name) order by name)
                          from drivers where active and org_id = v_t.org_id), '[]'::jsonb));
end $$;

create or replace function assign_by_link(p_link_token text, p_driver_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare v_trip uuid; v_no text;
begin
  select id, trip_no into v_trip, v_no from trips where link_token = p_link_token;
  if v_trip is null then raise exception 'Ugyldigt link'; end if;
  perform _assign(v_trip, p_driver_id, 'link', 'Valgt via "Hvem kører?"-mail', false);
  return v_no;
end $$;

-- ---------- Dispo: rettelser (kun eget firma) ----------------------------

create or replace function assign_driver(p_trip_id uuid, p_driver_id uuid, p_reason text default null, p_lock boolean default true)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform _check_trip(p_trip_id);
  perform _assign(p_trip_id, p_driver_id, _actor(), p_reason, p_lock);
end $$;

create or replace function move_shipments(p_shipment_ids uuid[], p_driver_id uuid, p_reason text default null)
returns int language plpgsql security definer set search_path = public as $$
declare v_trip uuid; v_old uuid; v_n int := 0; r record; v_trips uuid[];
begin
  perform _require_dispatcher();
  select array_agg(distinct sh.trip_id) into v_trips
    from shipments sh join trips t on t.id = sh.trip_id where sh.id = any (p_shipment_ids) and t.org_id = my_org();
  if coalesce(array_length(v_trips, 1), 0) <> 1
     or (select count(*) from shipments where id = any (p_shipment_ids)) <> (select count(*) from shipments where id = any (p_shipment_ids) and trip_id = v_trips[1]) then
    raise exception 'Sendingerne skal høre til én tur';
  end if;
  if not exists (select 1 from drivers where id = p_driver_id and active and org_id = my_org()) then raise exception 'Ukendt chauffør'; end if;
  for r in select sh.id, sh.trip_id, coalesce(sh.driver_id, tr.driver_id) as eff
             from shipments sh join trips tr on tr.id = sh.trip_id
            where sh.id = any (p_shipment_ids) and sh.status in ('missing','queued') loop
    update shipments set prev_driver_id = r.eff, driver_id = p_driver_id, moved_at = now() where id = r.id;
    v_trip := r.trip_id; v_old := r.eff; v_n := v_n + 1;
  end loop;
  if v_n > 0 then
    update trips set locked = true, assign_status = 'manual', updated_at = now() where id = v_trip;
    perform _log(v_trip, _actor(), 'shipments_moved',
                 jsonb_build_object('shipment_ids', p_shipment_ids, 'from', v_old, 'to', p_driver_id, 'reason', p_reason, 'count', v_n));
    perform _notify_haulers(v_trip, v_old, p_driver_id, v_n || ' sending(er) er flyttet til en anden chauffør.' ||
            coalesce(E'\nÅrsag: ' || p_reason, ''));
  end if;
  return v_n;
end $$;

create or replace function set_stop_date(p_stop_id uuid, p_date date) returns void
language plpgsql security definer set search_path = public as $$
declare v_trip uuid; v_old date;
begin
  select trip_id, delivery_date into v_trip, v_old from stops where id = p_stop_id;
  perform _check_trip(v_trip);
  update stops set delivery_date = p_date, date_estimated = false where id = p_stop_id;
  update trips set locked = true, updated_at = now() where id = v_trip;
  perform _log(v_trip, _actor(), 'stop_date_changed', jsonb_build_object('stop_id', p_stop_id, 'from', v_old, 'to', p_date));
end $$;

create or replace function set_shipment_status(p_shipment_id uuid, p_status text, p_reason text default null) returns void
language plpgsql security definer set search_path = public as $$
declare v_trip trips%rowtype; v_old text; v_ref text;
begin
  if p_status not in ('closed','cancelled','missing') then raise exception 'Ugyldig status'; end if;
  select sh.status, sh.loading_ref into v_old, v_ref from shipments sh where sh.id = p_shipment_id;
  select t.* into v_trip from trips t join shipments sh on sh.trip_id = t.id where sh.id = p_shipment_id;
  perform _check_trip(v_trip.id);
  if v_old = 'sent' and p_status <> 'missing' then raise exception 'Sendingen har allerede en sendt CMR'; end if;
  update shipments set status = p_status where id = p_shipment_id;
  update trips set locked = true, updated_at = now() where id = v_trip.id;
  if p_status = 'closed' then perform _usage(v_trip.org_id, 'shipment_closed', v_trip.trip_no, v_ref, p_shipment_id); end if;
  perform _log(v_trip.id, _actor(), 'shipment_status', jsonb_build_object('shipment_id', p_shipment_id, 'from', v_old, 'to', p_status, 'reason', p_reason));
end $$;

create or replace function set_trip_recipients(p_trip_id uuid, p_emails text[]) returns void
language plpgsql security definer set search_path = public as $$
declare v text[];
begin
  perform _check_trip(p_trip_id);
  select array_agg(distinct lower(trim(e))) into v from unnest(p_emails) e where trim(e) like '%_@_%._%';
  update trips set cmr_recipients = v, updated_at = now() where id = p_trip_id;
  perform _log(p_trip_id, _actor(), 'recipients_changed', jsonb_build_object('recipients', v));
end $$;

create or replace function set_trip_lock(p_trip_id uuid, p_locked boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _check_trip(p_trip_id);
  update trips set locked = p_locked, updated_at = now() where id = p_trip_id;
  perform _log(p_trip_id, _actor(), case when p_locked then 'locked' else 'unlocked' end, '{}');
end $$;

create or replace function resend_cmr(p_cmr_id uuid, p_recipients text[] default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare c cmr_docs%rowtype; v_id uuid; v_trip uuid;
begin
  select * into c from cmr_docs where id = p_cmr_id;
  select trip_id into v_trip from shipments where id = c.shipment_id;
  perform _check_trip(v_trip);
  if c.files_purged_at is not null then raise exception 'Filerne er slettet efter slettefristen'; end if;
  insert into cmr_docs (shipment_id, driver_id, kind, files, recipients, reason, note, gps)
  values (c.shipment_id, c.driver_id, c.kind, c.files, coalesce(p_recipients, c.recipients), c.reason, c.note, c.gps)
  returning id into v_id;
  perform _log(v_trip, _actor(), 'cmr_resend', jsonb_build_object('cmr_id', p_cmr_id, 'new_id', v_id));
  return v_id;
end $$;

-- ---------- Dispo: chauffører ------------------------------------------

create or replace function new_driver_token(p_driver_id uuid) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v text := encode(gen_random_bytes(18), 'hex');
begin
  perform _check_driver(p_driver_id);
  update drivers set token = v where id = p_driver_id;
  return v;
end $$;

create or replace function set_driver_active(p_driver_id uuid, p_active boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _check_driver(p_driver_id);
  update drivers set active = p_active, deactivated_at = case when p_active then null else now() end where id = p_driver_id;
end $$;

create or replace function save_driver(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid := nullif(p ->> 'id', '')::uuid;
begin
  perform _require_dispatcher();
  if coalesce(trim(p ->> 'name'), '') = '' then raise exception 'Navn mangler'; end if;
  if v is null then
    insert into drivers (org_id, name, phone, lang, hauler_name, hauler_email)
    values (my_org(), trim(p ->> 'name'), nullif(trim(p ->> 'phone'), ''), coalesce(nullif(p ->> 'lang', ''), 'en'),
            nullif(trim(p ->> 'haulerName'), ''), nullif(lower(trim(p ->> 'haulerEmail')), ''))
    returning id into v;
  else
    perform _check_driver(v);
    update drivers set name = trim(p ->> 'name'), phone = nullif(trim(p ->> 'phone'), ''),
           lang = coalesce(nullif(p ->> 'lang', ''), lang), hauler_name = nullif(trim(p ->> 'haulerName'), ''),
           hauler_email = nullif(lower(trim(p ->> 'haulerEmail')), '')
     where id = v;
  end if;
  return v;
end $$;

create or replace function add_driver_id(p_driver_id uuid, p_id text, p_kind text default 'truck') returns text
language plpgsql security definer set search_path = public as $$
declare v text := norm_id(p_id);
begin
  perform _check_driver(p_driver_id);
  if v = '' then raise exception 'Reg.nr. mangler'; end if;
  insert into driver_ids (driver_id, id_norm, kind, source) values (p_driver_id, v, coalesce(p_kind, 'truck'), 'manual')
  on conflict (driver_id, id_norm) do update set kind = excluded.kind, source = 'manual';
  return v;
end $$;

create or replace function remove_driver_id(p_driver_id uuid, p_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _check_driver(p_driver_id);
  delete from driver_ids where driver_id = p_driver_id and id_norm = norm_id(p_id);
end $$;

create or replace function delete_driver(p_driver_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _check_driver(p_driver_id);
  if exists (select 1 from drivers where id = p_driver_id and active) then raise exception 'Deaktivér chaufføren først'; end if;
  delete from drivers where id = p_driver_id;
end $$;

-- ---------- Dispo: læsning ----------------------------------------------

create or replace function dispo_me() returns jsonb
language sql stable security definer set search_path = public as $$
  with me as (select lower(coalesce(auth.jwt() ->> 'email', '')) as email, my_org() as org)
  select jsonb_build_object(
    'email', me.email, 'isDispatcher', me.org is not null,
    'name', (select d.name from dispatchers d where d.email = me.email and d.org_id = me.org),
    'role', (select d.role from dispatchers d where d.email = me.email and d.org_id = me.org),
    'org', (select jsonb_build_object('id', o.id, 'name', o.name, 'slug', o.slug) from orgs o where o.id = me.org),
    'orgs', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'name', o.name) order by o.name)
                        from dispatchers d join orgs o on o.id = d.org_id and o.active where d.email = me.email), '[]'::jsonb))
  from me;
$$;

create or replace function dispo_select_org(p_org uuid) returns void
language plpgsql security definer set search_path = public as $$
declare e text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  if not exists (select 1 from dispatchers d join orgs o on o.id = d.org_id and o.active where d.email = e and d.org_id = p_org) then
    raise exception 'Du er ikke disponent i det firma';
  end if;
  insert into dispatcher_prefs (email, current_org) values (e, p_org)
  on conflict (email) do update set current_org = excluded.current_org;
end $$;

create or replace function dispo_overview() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_org uuid := my_org();
begin
  perform _require_dispatcher();
  return jsonb_build_object(
    'missing', coalesce((select jsonb_agg(to_jsonb(m) order by m.days_late desc, m.delivery_date, m.trip_no, m.stop_seq)
                           from missing_cmr m where m.org_id = v_org), '[]'::jsonb),
    'unassigned', coalesce((select jsonb_agg(jsonb_build_object(
                     'id', t.id, 'tripNo', t.trip_no, 'truck', t.truck, 'vehicleIds', t.vehicle_ids, 'receivedAt', t.received_at,
                     'askedAt', t.asked_at, 'firstDate', (select min(delivery_date) from stops where trip_id = t.id),
                     'open', (select count(*) from shipments where trip_id = t.id and status in ('missing','queued')))
                     order by t.received_at desc)
                     from trips t where t.org_id = v_org and t.driver_id is null
                      and exists (select 1 from shipments s where s.trip_id = t.id and s.status in ('missing','queued')
                                  and s.driver_id is null)), '[]'::jsonb),
    'errors', coalesce((select jsonb_agg(jsonb_build_object(
                     'id', c.id, 'tripId', t.id, 'tripNo', t.trip_no, 'loadingRef', sh.loading_ref, 'error', c.error,
                     'recipients', c.recipients, 'createdAt', c.created_at) order by c.created_at desc)
                     from cmr_docs c join shipments sh on sh.id = c.shipment_id join trips t on t.id = sh.trip_id
                    where t.org_id = v_org and c.status = 'error' and sh.status = 'queued'), '[]'::jsonb),
    'sentToday', (select count(*) from cmr_docs c join shipments sh on sh.id = c.shipment_id join trips t on t.id = sh.trip_id
                   where t.org_id = v_org and c.status = 'sent' and c.sent_at > date_trunc('day', now())),
    'now', now());
end $$;

create or replace function dispo_trips(p_search text default null, p_scope text default 'open') returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare q text := nullif(norm_id(p_search), ''); v_org uuid := my_org();
begin
  perform _require_dispatcher();
  return coalesce((
    select jsonb_agg(x order by x ->> 'firstDate' desc nulls last, x ->> 'tripNo') from (
      select jsonb_build_object(
        'id', t.id, 'tripNo', t.trip_no, 'truck', t.truck, 'trailer', t.trailer, 'locked', t.locked,
        'assignStatus', t.assign_status, 'driverId', t.driver_id, 'driverName', d.name, 'hauler', d.hauler_name,
        'receivedAt', t.received_at,
        'firstDate', (select min(delivery_date) from stops where trip_id = t.id),
        'lastDate',  (select max(delivery_date) from stops where trip_id = t.id),
        'stops', (select count(*) from stops where trip_id = t.id),
        'cities', (select string_agg(coalesce(city, '?'), ' · ' order by seq) from stops where trip_id = t.id),
        'total',  (select count(*) from shipments where trip_id = t.id and status <> 'cancelled'),
        'open',   (select count(*) from shipments where trip_id = t.id and status in ('missing','queued')),
        'sent',   (select count(*) from shipments where trip_id = t.id and status = 'sent'),
        'moved',  (select count(*) from shipments where trip_id = t.id and driver_id is not null)) as x
      from trips t left join drivers d on d.id = t.driver_id
      where t.org_id = v_org
        and (p_scope = 'all' or exists (select 1 from shipments s where s.trip_id = t.id and s.status in ('missing','queued')))
        and (q is null or norm_id(t.trip_no) like '%' || q || '%' or exists (select 1 from unnest(t.vehicle_ids) v where v like '%' || q || '%')
             or norm_id(d.name) like '%' || q || '%'
             or exists (select 1 from shipments s where s.trip_id = t.id and norm_id(s.loading_ref) like '%' || q || '%'))
      limit 300) z), '[]'::jsonb);
end $$;

create or replace function dispo_trip(p_trip_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare t trips%rowtype;
begin
  perform _check_trip(p_trip_id);
  select * into t from trips where id = p_trip_id;
  return jsonb_build_object(
    'id', t.id, 'tripNo', t.trip_no, 'truck', t.truck, 'trailer', t.trailer, 'otherId', t.other_id, 'vehicleIds', t.vehicle_ids,
    'km', t.km, 'locked', t.locked, 'assignStatus', t.assign_status, 'askedAt', t.asked_at,
    'dispoEmail', t.dispo_email, 'haulerEmail', t.hauler_email, 'receivedAt', t.received_at, 'updatedAt', t.updated_at,
    'recipients', to_jsonb(coalesce(t.cmr_recipients, array_remove(array[t.dispo_email], null))),
    'ccRecipients', (select to_jsonb(cc_recipients) from orgs where id = t.org_id),
    'customRecipients', t.cmr_recipients is not null,
    'warnings', t.warnings, 'rawSubject', t.raw_subject, 'rawBody', t.raw_body, 'linkToken', t.link_token,
    'driver', (select jsonb_build_object('id', id, 'name', name, 'hauler', hauler_name, 'lang', lang) from drivers where id = t.driver_id),
    'prevDriver', (select jsonb_build_object('id', id, 'name', name) from drivers where id = t.prev_driver_id),
    'reassignedAt', t.reassigned_at,
    'stops', coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'seq', s.seq, 'name', s.name, 'street', s.street, 'postal', s.postal, 'city', s.city, 'country', s.country,
        'date', s.delivery_date, 'dateEstimated', s.date_estimated, 'from', s.time_from, 'to', s.time_to,
        'mark', s.mark, 'comment', s.comment) order by s.seq) from stops s where s.trip_id = t.id), '[]'::jsonb),
    'shipments', coalesce((select jsonb_agg(jsonb_build_object(
        'id', sh.id, 'stopId', sh.stop_id, 'key', sh.ship_key, 'loadingRef', sh.loading_ref, 'pickupName', sh.pickup_name,
        'pickupCity', sh.pickup_city, 'loadedDate', sh.loaded_date, 'goods', sh.goods, 'dest', sh.dest, 'status', sh.status,
        'driverId', coalesce(sh.driver_id, t.driver_id), 'driverName', dr.name, 'moved', sh.driver_id is not null,
        'prevDriverName', (select name from drivers where id = sh.prev_driver_id), 'movedAt', sh.moved_at,
        'docs', coalesce((select jsonb_agg(jsonb_build_object(
            'id', c.id, 'kind', c.kind, 'status', c.status, 'files', c.files, 'recipients', c.recipients, 'reason', c.reason,
            'note', c.note, 'gps', c.gps, 'error', c.error, 'attempts', c.attempts, 'createdAt', c.created_at, 'sentAt', c.sent_at,
            'filesPurged', c.files_purged_at is not null, 'driverName', (select name from drivers where id = c.driver_id))
            order by c.created_at desc) from cmr_docs c where c.shipment_id = sh.id), '[]'::jsonb))
        order by st.seq nulls last, sh.ship_key)
        from shipments sh left join stops st on st.id = sh.stop_id
        left join drivers dr on dr.id = coalesce(sh.driver_id, t.driver_id)
        where sh.trip_id = t.id), '[]'::jsonb),
    'log', coalesce((select jsonb_agg(jsonb_build_object('at', l.at, 'actor', l.actor, 'action', l.action, 'details', l.details)
        order by l.at desc, l.id desc) from trip_log l where l.trip_id = t.id), '[]'::jsonb));
end $$;

create or replace function dispo_drivers() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_org uuid := my_org();
begin
  perform _require_dispatcher();
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', d.id, 'name', d.name, 'phone', d.phone, 'lang', d.lang, 'haulerName', d.hauler_name, 'haulerEmail', d.hauler_email,
      'active', d.active, 'token', d.token, 'createdAt', d.created_at, 'deactivatedAt', d.deactivated_at,
      'ids', coalesce((select jsonb_agg(jsonb_build_object('id', i.id_norm, 'kind', i.kind, 'source', i.source, 'lastSeen', i.last_seen)
                         order by i.kind, i.id_norm) from driver_ids i where i.driver_id = d.id), '[]'::jsonb),
      'contacts', coalesce((select jsonb_agg(c.email order by c.email) from driver_contacts c where c.driver_id = d.id), '[]'::jsonb),
      'open', (select count(*) from shipments s join trips t on t.id = s.trip_id
                where coalesce(s.driver_id, t.driver_id) = d.id and s.status in ('missing','queued')))
      order by d.active desc, d.hauler_name nulls last, d.name) from drivers d where d.org_id = v_org), '[]'::jsonb);
end $$;

-- ---------- Dispo: indstillinger, brugere og forbrug (admin) -------------

create or replace function dispo_settings() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare o orgs%rowtype;
begin
  perform _require_dispatcher();
  select * into o from orgs where id = my_org();
  return jsonb_build_object(
    'isAdmin', is_org_admin(), 'name', o.name, 'slug', o.slug, 'inboundAddress', o.inbound_address,
    'allowedSenders', o.allowed_senders, 'ccRecipients', o.cc_recipients, 'mailFromName', o.mail_from_name, 'replyTo', o.reply_to,
    'confirmIngest', o.confirm_ingest, 'digestEnabled', o.digest_enabled, 'prevDriverDays', o.prev_driver_days,
    'fileDays', o.file_days, 'tripDays', o.trip_days, 'rawDays', o.raw_days, 'driverDays', o.driver_days,
    'alertEmails', o.alert_emails, 'alertQuietHours', o.alert_quiet_hours, 'lastMailAt', o.last_mail_at,
    'unitPrice', o.unit_price, 'freeUnits', o.free_units, 'currency', o.currency);
end $$;

create or replace function _clean_emails(p text[], p_allow_domain boolean default false) returns text[]
language plpgsql immutable as $$
declare v text[]; bad text;
begin
  select array_agg(distinct lower(trim(e))) into v from unnest(coalesce(p, '{}')) e where trim(e) <> '';
  select e into bad from unnest(coalesce(v, '{}')) e
   where not (e ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or (p_allow_domain and e ~ '^@[^@\s]+\.[^@\s]+$')) limit 1;
  if bad is not null then raise exception 'Ugyldig mail: %', bad; end if;
  return coalesce(v, '{}');
end $$;

-- Indgående adresse, pris og gratis enheder sættes af den, der driver platformen (SQL/service-nøgle)
create or replace function save_settings(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _require_admin();
  update orgs set
    name              = coalesce(nullif(trim(p ->> 'name'), ''), name),
    allowed_senders   = case when p ? 'allowedSenders' then _clean_emails(array(select jsonb_array_elements_text(p -> 'allowedSenders')), true) else allowed_senders end,
    cc_recipients     = case when p ? 'ccRecipients'   then _clean_emails(array(select jsonb_array_elements_text(p -> 'ccRecipients'))) else cc_recipients end,
    alert_emails      = case when p ? 'alertEmails'    then _clean_emails(array(select jsonb_array_elements_text(p -> 'alertEmails'))) else alert_emails end,
    mail_from_name    = case when p ? 'mailFromName' then nullif(trim(p ->> 'mailFromName'), '') else mail_from_name end,
    reply_to          = case when p ? 'replyTo' then (_clean_emails(array_remove(array[p ->> 'replyTo'], null)))[1] else reply_to end,
    confirm_ingest    = coalesce((p ->> 'confirmIngest')::boolean, confirm_ingest),
    digest_enabled    = coalesce((p ->> 'digestEnabled')::boolean, digest_enabled),
    prev_driver_days  = coalesce((p ->> 'prevDriverDays')::int, prev_driver_days),
    file_days         = coalesce((p ->> 'fileDays')::int, file_days),
    trip_days         = coalesce((p ->> 'tripDays')::int, trip_days),
    raw_days          = coalesce((p ->> 'rawDays')::int, raw_days),
    driver_days       = coalesce((p ->> 'driverDays')::int, driver_days),
    alert_quiet_hours = coalesce((p ->> 'alertQuietHours')::int, alert_quiet_hours)
  where id = my_org();
end $$;

create or replace function dispo_members() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_agg(jsonb_build_object('email', email, 'name', name, 'role', role) order by role, name)
                     from dispatchers where org_id = my_org()), '[]'::jsonb);
end $$;

-- Bemærk: brugeren skal også kunne logge ind (Supabase Auth: inviteret bruger, adgangskode eller Microsoft-login)
create or replace function save_member(p_email text, p_name text, p_role text default 'dispatcher') returns void
language plpgsql security definer set search_path = public as $$
declare e text := (_clean_emails(array[p_email]))[1];
begin
  perform _require_admin();
  if e is null then raise exception 'Mail mangler'; end if;
  if p_role not in ('admin','dispatcher') then raise exception 'Ugyldig rolle'; end if;
  if e = lower(auth.jwt() ->> 'email') and p_role <> 'admin' then raise exception 'Du kan ikke fjerne din egen admin-rolle'; end if;
  insert into dispatchers (org_id, email, name, role) values (my_org(), e, coalesce(nullif(trim(p_name), ''), e), p_role)
  on conflict (org_id, email) do update set name = excluded.name, role = excluded.role;
end $$;

create or replace function remove_member(p_email text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _require_admin();
  if lower(p_email) = lower(auth.jwt() ->> 'email') then raise exception 'Du kan ikke fjerne dig selv'; end if;
  delete from dispatchers where org_id = my_org() and email = lower(p_email);
end $$;

create or replace function dispo_usage(p_months int default 12) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_agg(to_jsonb(u) - 'org_id' order by u.month desc)
                     from usage_monthly u where u.org_id = my_org()
                      and u.month >= to_char((now() at time zone 'Europe/Copenhagen') - make_interval(months => p_months - 1), 'YYYY-MM')),
                  '[]'::jsonb);
end $$;

-- ---------- Workeren: afsendelse ---------------------------------------

create or replace function mark_cmr_sent(p_id uuid, p_ok boolean, p_error text default null) returns void
language plpgsql security definer set search_path = public as $$
declare c cmr_docs%rowtype; v_trip trips%rowtype; v_ref text;
begin
  update cmr_docs set
     attempts = attempts + case when p_ok then 0 else 1 end,
     status   = case when p_ok then 'sent' when attempts + 1 >= 3 then 'error' else 'pending' end,
     sent_at  = case when p_ok then now() end,
     last_attempt_at = now(),
     error    = case when p_ok then null else p_error end
   where id = p_id
  returning * into c;
  if not found then return; end if;
  select t.* into v_trip from trips t join shipments s on s.trip_id = t.id where s.id = c.shipment_id;
  select loading_ref into v_ref from shipments where id = c.shipment_id;
  if p_ok then
    update shipments set status = 'sent' where id = c.shipment_id;
    perform _usage(v_trip.org_id, 'shipment_done', v_trip.trip_no, v_ref, c.shipment_id);
    perform _usage(v_trip.org_id, 'cmr_mail', v_trip.trip_no, v_ref, c.shipment_id);
    perform _log(v_trip.id, 'system', 'cmr_sent', jsonb_build_object('cmr_id', p_id));
  else
    perform _log(v_trip.id, 'system', 'cmr_send_failed', jsonb_build_object('cmr_id', p_id, 'error', p_error, 'final', c.status = 'error'));
    if c.status = 'error' and v_trip.dispo_email is not null then
      insert into mail_outbox (org_id, kind, to_emails, subject, body)
      values (v_trip.org_id, 'cmr_failed', array[v_trip.dispo_email], 'CMR kunne ikke sendes · tur ' || v_trip.trip_no || coalesce(' · ref ' || v_ref, ''),
              'Chaufføren har indsendt en CMR, men mailen kunne ikke sendes efter 3 forsøg.' ||
              E'\n\nTur: ' || v_trip.trip_no || coalesce(E'\nLoading ref: ' || v_ref, '') ||
              E'\nModtagere: ' || array_to_string(c.recipients, ', ') || E'\nFejl: ' || coalesce(p_error, '?') ||
              E'\n\nRet modtagerne og tryk "Send igen" på turen i dispo-siden.');
    end if;
  end if;
end $$;

create or replace function mark_mail_sent(p_id bigint, p_ok boolean, p_error text default null) returns void
language plpgsql security definer set search_path = public as $$
declare m mail_outbox%rowtype;
begin
  update mail_outbox set
     attempts = attempts + case when p_ok then 0 else 1 end,
     last_attempt_at = now(),
     status   = case when p_ok then 'sent' when attempts + 1 >= 3 then 'error' else 'pending' end,
     sent_at  = case when p_ok then now() end,
     error    = case when p_ok then null else p_error end
   where id = p_id
  returning * into m;
  if p_ok and m.org_id is not null then perform _usage(m.org_id, 'mail', null, m.kind); end if;
end $$;

create or replace function pending_cmr(p_limit int default 5) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x ->> 'created_at'), '[]'::jsonb) from (
    select jsonb_build_object(
      'id', c.id, 'kind', c.kind, 'files', c.files, 'recipients', c.recipients, 'reason', c.reason, 'note', c.note,
      'gps', c.gps, 'attempts', c.attempts, 'created_at', c.created_at,
      'org', jsonb_build_object('name', o.name, 'from_name', o.mail_from_name, 'reply_to', o.reply_to, 'cc_recipients', o.cc_recipients),
      'trip', jsonb_build_object('no', tr.trip_no, 'truck', tr.truck, 'trailer', tr.trailer, 'dispo_email', tr.dispo_email),
      'stop', jsonb_build_object('seq', st.seq, 'name', st.name, 'postal', st.postal, 'city', st.city, 'date', st.delivery_date),
      'shipment', jsonb_build_object('loading_ref', sh.loading_ref, 'pickup_name', sh.pickup_name, 'pickup_city', sh.pickup_city,
                                     'dest', sh.dest, 'goods', sh.goods),
      'driver', jsonb_build_object('name', dr.name, 'hauler', dr.hauler_name)) as x
    from cmr_docs c
    join shipments sh   on sh.id = c.shipment_id
    join trips tr       on tr.id = sh.trip_id
    join orgs o         on o.id = tr.org_id
    left join stops st  on st.id = sh.stop_id
    left join drivers dr on dr.id = c.driver_id
    where c.status = 'pending'
      and (c.attempts = 0 or c.last_attempt_at < now() - make_interval(mins => 5 * c.attempts))
    order by c.created_at
    limit p_limit) q;
$$;

drop function if exists pending_mail(int);
create or replace function pending_mail(p_limit int default 10) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', m.id, 'kind', m.kind, 'to_emails', m.to_emails, 'subject', m.subject, 'body', m.body, 'org_id', m.org_id,
           'from_name', o.mail_from_name, 'reply_to', o.reply_to) order by m.id), '[]'::jsonb)
    from (select * from mail_outbox
           where status = 'pending' and (attempts = 0 or last_attempt_at < now() - make_interval(mins => 5 * attempts))
           order by id limit p_limit) m
    left join orgs o on o.id = m.org_id;
$$;

create or replace function queue_who_drives(p_trip_id uuid, p_app_url text) returns boolean
language plpgsql security definer set search_path = public as $$
declare t trips%rowtype; v_list text;
begin
  select * into t from trips where id = p_trip_id for update;
  if not found or t.driver_id is not null or t.locked or t.asked_at is not null or t.dispo_email is null then
    return false;
  end if;
  select string_agg('• ' || d.name || coalesce(' (' || d.hauler_name || ')', '') || E'\n  ' ||
                    p_app_url || 'assign.html?l=' || t.link_token || '&d=' || d.id, E'\n' order by d.hauler_name nulls last, d.name)
    into v_list from drivers d where d.active and d.org_id = t.org_id;
  insert into mail_outbox (org_id, kind, to_emails, subject, body)
  values (t.org_id, 'who_drives', array[t.dispo_email],
          'Hvem kører tur ' || t.trip_no || '? (' || coalesce(nullif(array_to_string(t.vehicle_ids, ' / '), ''), 'intet reg.nr.') || ')',
          'Appen kender ikke reg.nr. ' || coalesce(nullif(array_to_string(t.vehicle_ids, ' / '), ''), '(mangler)') ||
          ' på tur ' || t.trip_no || E'.\nKlik på chaufføren, der kører turen. Appen husker bilen til næste gang.\n\n' ||
          coalesce(v_list, '(Der er ingen aktive chauffører endnu)') ||
          E'\n\nNy chauffør eller andet valg: ' || p_app_url || 'dispo.html#tur-' || t.id);
  update trips set asked_at = now() where id = t.id;
  perform _log(t.id, 'system', 'who_drives_sent', jsonb_build_object('to', t.dispo_email));
  return true;
end $$;

create or replace function queue_digest(p_app_url text, p_tz text default 'Europe/Copenhagen') returns int
language plpgsql security definer set search_path = public as $$
declare r record; v_n int := 0; v_today date := (now() at time zone p_tz)::date;
begin
  for r in
    select m.org_id, m.dispo_email, count(*) as n,
           string_agg('• Tur ' || m.trip_no || ' · stop ' || coalesce(m.stop_seq::text, '?') || ' ' || coalesce(m.stop_city, '') ||
                      ' · ' || coalesce(to_char(m.delivery_date, 'DD.MM'), '?') || ' (' || m.days_late || case when m.days_late = 1 then ' dag)' else ' dage)' end ||
                      ' · ' || coalesce(m.driver_name, 'ingen chauffør') ||
                      coalesce(' · ref ' || m.loading_ref, '') ||
                      case when m.status = 'queued' then ' · CMR modtaget, men ikke sendt endnu' else '' end,
                      E'\n' order by m.days_late desc, m.trip_no, m.stop_seq) as lines
      from missing_cmr m join orgs o on o.id = m.org_id and o.active and o.digest_enabled
     where m.days_late >= 1 and m.dispo_email is not null
     group by m.org_id, m.dispo_email
  loop
    if not exists (select 1 from mail_outbox x where x.kind = 'digest' and x.org_id = r.org_id and x.to_emails = array[r.dispo_email]
                    and (x.created_at at time zone p_tz)::date = v_today) then
      insert into mail_outbox (org_id, kind, to_emails, subject, body)
      values (r.org_id, 'digest', array[r.dispo_email], 'CMR mangler: ' || r.n || ' sending' || case when r.n = 1 then '' else 'er' end,
              E'Disse sendinger mangler stadig CMR mindst 1 dag efter levering:\n\n' || r.lines ||
              E'\n\nÅbn oversigten: ' || p_app_url || 'dispo.html#oversigt');
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end $$;

-- ---------- Overvågning ------------------------------------------------
-- Kaldes af Workeren hver time på hverdage. Højst én alarm af hver slags pr. firma pr. dag.

create or replace function queue_alerts(p_platform_email text default null, p_tz text default 'Europe/Copenhagen',
                                        p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare
  o orgs%rowtype; v_to text[]; v_n int := 0; v_today date := (now() at time zone p_tz)::date;   -- højst én alarm pr. rigtig dag
  v_dow int := extract(isodow from p_now at time zone p_tz); v_quiet int; v_failed int; v_stuck int;
begin
  if v_dow > 5 then return 0; end if;                                    -- ikke i weekenden
  for o in select * from orgs where active loop
    v_to := case when cardinality(o.alert_emails) > 0 then o.alert_emails
                 else coalesce((select array_agg(email) from dispatchers where org_id = o.id and role = 'admin'), '{}') end;
    if p_platform_email is not null then v_to := array(select distinct e from unnest(v_to || lower(p_platform_email)) e); end if;
    continue when cardinality(v_to) = 0;

    -- Ingen rutemails i X timer (mandag tæller weekenden ikke med)
    v_quiet := o.alert_quiet_hours + case when v_dow = 1 then 48 else 0 end;
    if o.last_mail_at is not null and o.last_mail_at < p_now - make_interval(hours => v_quiet)
       and not exists (select 1 from mail_outbox x where x.org_id = o.id and x.kind = 'alert_no_mail' and (x.created_at at time zone p_tz)::date = v_today) then
      insert into mail_outbox (org_id, kind, to_emails, subject, body)
      values (o.id, 'alert_no_mail', v_to, 'CMR-appen: ingen rutemails siden ' || to_char(o.last_mail_at at time zone p_tz, 'DD.MM HH24:MI'),
              'Der er ikke kommet rutemails til CMR-appen for ' || o.name || ' siden ' || to_char(o.last_mail_at at time zone p_tz, 'DD.MM.YYYY HH24:MI') || '.' ||
              E'\n\nTjek at rutemails stadig sendes/videresendes til ' || coalesce(o.inbound_address, 'appens adresse') ||
              ', og at afsenderen står på listen over godkendte afsendere.');
      v_n := v_n + 1;
    end if;

    -- CMR'er eller beskeder, der ikke kunne sendes, eller som har ventet over 30 minutter
    select count(*) into v_failed from cmr_docs c join shipments s on s.id = c.shipment_id join trips t on t.id = s.trip_id
     where t.org_id = o.id and c.status = 'error' and c.last_attempt_at > now() - interval '24 hours';
    select count(*) into v_stuck from cmr_docs c join shipments s on s.id = c.shipment_id join trips t on t.id = s.trip_id
     where t.org_id = o.id and c.status = 'pending' and c.created_at < now() - interval '30 minutes';
    if (v_failed > 0 or v_stuck > 0)
       and not exists (select 1 from mail_outbox x where x.org_id = o.id and x.kind = 'alert_send' and (x.created_at at time zone p_tz)::date = v_today) then
      insert into mail_outbox (org_id, kind, to_emails, subject, body)
      values (o.id, 'alert_send', v_to, 'CMR-appen: problemer med afsendelse',
              'Status for ' || o.name || E':\n\n' ||
              '• CMR''er, der ikke kunne sendes (seneste døgn): ' || v_failed || E'\n' ||
              '• CMR''er, der har ventet over 30 minutter: ' || v_stuck ||
              E'\n\nSe "Fejl ved afsendelse" på dispo-sidens oversigt.');
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end $$;

-- Til /health?deep=1 og overvågningstjenester
create or replace function health() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'db', 'ok', 'now', now(),
    'pendingCmr', (select count(*) from cmr_docs where status = 'pending'),
    'oldestPendingMinutes', (select round(extract(epoch from now() - min(created_at)) / 60) from cmr_docs where status = 'pending'),
    'errors24h', (select count(*) from cmr_docs where status = 'error' and last_attempt_at > now() - interval '24 hours'),
    'pendingMail', (select count(*) from mail_outbox where status = 'pending'),
    'orgs', (select count(*) from orgs where active));
$$;

-- ---------- Sletning efter firmaets frister ------------------------------

create or replace function files_to_purge(p_days int default null) returns table (cmr_id uuid, files text[])
language sql stable security definer set search_path = public as $$
  select c.id, c.files from cmr_docs c
    join shipments s on s.id = c.shipment_id join trips t on t.id = s.trip_id join orgs o on o.id = t.org_id
   where c.files_purged_at is null
     and ((c.status = 'sent'  and c.sent_at    < now() - make_interval(days => coalesce(p_days, o.file_days)))
       or (c.status = 'error' and c.created_at < now() - make_interval(days => coalesce(p_days, o.file_days))))
     and not exists (select 1 from cmr_docs n where n.files && c.files and n.status = 'pending')
   limit 200;
$$;

create or replace function purge_old_data(p_trip_days int default null, p_raw_days int default null, p_driver_days int default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_raw int; v_trips int; v_drivers int; v_mail int; v_usage int;
begin
  update trips t set raw_body = null, raw_subject = null
    from orgs o
   where o.id = t.org_id and t.raw_body is not null
     and t.received_at < now() - make_interval(days => coalesce(p_raw_days, o.raw_days));
  get diagnostics v_raw = row_count;

  delete from trips t using orgs o
   where o.id = t.org_id
     and t.updated_at < now() - make_interval(days => coalesce(p_trip_days, o.trip_days))
     and not exists (select 1 from shipments s where s.trip_id = t.id and s.status in ('missing','queued'))
     and not exists (select 1 from cmr_docs c join shipments s on s.id = c.shipment_id
                      where s.trip_id = t.id
                        and (c.files_purged_at is null or c.sent_at > now() - make_interval(days => coalesce(p_trip_days, o.trip_days))));
  get diagnostics v_trips = row_count;

  delete from drivers d using orgs o
   where o.id = d.org_id and not d.active
     and d.deactivated_at < now() - make_interval(days => coalesce(p_driver_days, o.driver_days));
  get diagnostics v_drivers = row_count;

  delete from mail_outbox where status <> 'pending' and created_at < now() - interval '30 days';
  get diagnostics v_mail = row_count;

  delete from usage_events where at < now() - interval '6 years';      -- afregningsgrundlag (bogføringsloven: 5 år + løbende år)
  get diagnostics v_usage = row_count;

  return jsonb_build_object('raw_cleared', v_raw, 'trips_deleted', v_trips, 'drivers_deleted', v_drivers,
                            'mails_deleted', v_mail, 'usage_deleted', v_usage);
end $$;

-- ---------- Rettigheder ----------------------------------------------

do $$
declare f text;
begin
  for f in
    select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname in (
       'norm_id','is_dispatcher','valid_driver_token','_log','_actor','_notify_haulers','_assign','ingest_trip',
       'get_driver_data','submit_cmr','assign_link_info','assign_by_link','_require_dispatcher','assign_driver',
       'move_shipments','set_stop_date','set_shipment_status','set_trip_recipients','set_trip_lock','new_driver_token',
       'set_driver_active','resend_cmr','mark_cmr_sent','mark_mail_sent','files_to_purge','mark_files_purged','purge_old_data',
       'pending_cmr','pending_mail','queue_who_drives','queue_digest',
       'dispo_me','dispo_overview','dispo_trips','dispo_trip','dispo_drivers','save_driver','add_driver_id','remove_driver_id','delete_driver',
       'my_org','is_org_admin','_require_admin','_check_trip','_check_driver','can_read_cmr_file','_usage','org_for_inbound',
       'dispo_select_org','dispo_settings','_clean_emails','save_settings','dispo_members','save_member','remove_member','dispo_usage',
       'queue_alerts','health')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;

grant execute on function norm_id(text)                to anon, authenticated, service_role;
grant execute on function my_org()                     to authenticated, service_role;
grant execute on function is_dispatcher()              to anon, authenticated, service_role;
grant execute on function is_org_admin()               to authenticated, service_role;
grant execute on function can_read_cmr_file(text)      to authenticated, service_role;
grant execute on function valid_driver_token(text)     to anon, authenticated, service_role;
grant execute on function get_driver_data(text)        to anon, authenticated;
grant execute on function submit_cmr(text, uuid, text, text[], text[], text, text, text, uuid) to anon, authenticated;
grant execute on function assign_link_info(text)       to anon, authenticated;
grant execute on function assign_by_link(text, uuid)   to anon, authenticated;
grant execute on function assign_driver(uuid, uuid, text, boolean)    to authenticated;
grant execute on function move_shipments(uuid[], uuid, text)          to authenticated;
grant execute on function set_stop_date(uuid, date)                   to authenticated;
grant execute on function set_shipment_status(uuid, text, text)       to authenticated;
grant execute on function set_trip_recipients(uuid, text[])           to authenticated;
grant execute on function set_trip_lock(uuid, boolean)                to authenticated;
grant execute on function new_driver_token(uuid)                      to authenticated;
grant execute on function set_driver_active(uuid, boolean)            to authenticated;
grant execute on function resend_cmr(uuid, text[])                    to authenticated;
grant execute on function dispo_me()                                  to authenticated;
grant execute on function dispo_select_org(uuid)                      to authenticated;
grant execute on function dispo_overview()                            to authenticated;
grant execute on function dispo_trips(text, text)                     to authenticated;
grant execute on function dispo_trip(uuid)                            to authenticated;
grant execute on function dispo_drivers()                             to authenticated;
grant execute on function save_driver(jsonb)                          to authenticated;
grant execute on function add_driver_id(uuid, text, text)             to authenticated;
grant execute on function remove_driver_id(uuid, text)                to authenticated;
grant execute on function delete_driver(uuid)                         to authenticated;
grant execute on function dispo_settings()                            to authenticated;
grant execute on function save_settings(jsonb)                        to authenticated;
grant execute on function dispo_members()                             to authenticated;
grant execute on function save_member(text, text, text)               to authenticated;
grant execute on function remove_member(text)                         to authenticated;
grant execute on function dispo_usage(int)                            to authenticated;
grant execute on function ingest_trip(jsonb, text, text, text, text, uuid) to service_role;
grant execute on function org_for_inbound(text)                       to service_role;
grant execute on function mark_cmr_sent(uuid, boolean, text)          to service_role;
grant execute on function mark_mail_sent(bigint, boolean, text)       to service_role;
grant execute on function files_to_purge(int)                         to service_role;
grant execute on function mark_files_purged(uuid[])                   to service_role;
grant execute on function purge_old_data(int, int, int)               to service_role;
grant execute on function pending_cmr(int)                            to service_role;
grant execute on function pending_mail(int)                           to service_role;
grant execute on function queue_who_drives(uuid, text)                to service_role;
grant execute on function queue_digest(text, text)                    to service_role;
grant execute on function queue_alerts(text, text, timestamptz)       to service_role;
grant execute on function health()                                    to service_role;
grant select on missing_cmr to authenticated, service_role;
revoke all on usage_monthly from public, anon, authenticated;
grant select on usage_monthly to service_role;
