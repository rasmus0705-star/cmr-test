-- =====================================================================
-- CMR-app · v1.1 · Supabase-skema
-- Kør i Supabase: SQL Editor → indsæt hele filen → Run. Kør derefter storage.sql.
-- Filen kan køres igen, også oven på v1 (tilføjer nye kolonner og erstatter funktioner).
-- =====================================================================

create extension if not exists pgcrypto;
set search_path = public, extensions;

-- Fjern v1-udgaver med andre parametre (ellers bliver kaldene tvetydige)
drop function if exists _assign(uuid, uuid);
drop function if exists assign_driver(uuid, uuid);
drop function if exists submit_cmr(text, uuid, text, text[], text[], text, text, text);
-- The deployed CMR Test v1 also had an overload with PDF metadata.
drop function if exists submit_cmr(text, uuid, text, text[], text[], text, text, text, int, timestamptz);
drop function if exists save_driver(uuid, jsonb, jsonb, boolean);
drop function if exists preview_assignment(text, uuid);

create or replace function norm_id(t text) returns text
language sql immutable as $$ select regexp_replace(upper(coalesce(t, '')), '[^A-Z0-9]', '', 'g') $$;

-- ---------- Tabeller --------------------------------------------------

create table if not exists dispatchers (
  email text primary key check (email = lower(email)),
  name  text not null
);

create table if not exists drivers (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  phone        text,
  lang         text not null default 'en' check (lang in ('da','en','pl','lt','lv','ro','bg','uk','ru')),
  hauler_name  text,
  hauler_email text,
  token        text not null unique default encode(gen_random_bytes(18), 'hex'),
  active       boolean not null default true,
  created_at   timestamptz not null default now()
);
alter table drivers add column if not exists deactivated_at timestamptz;

create table if not exists driver_ids (
  driver_id uuid not null references drivers(id) on delete cascade,
  id_norm   text not null check (id_norm ~ '^[A-Z0-9]+$'),
  kind      text not null default 'truck'  check (kind in ('truck','trailer','other')),
  source    text not null default 'manual' check (source in ('manual','learned')),
  last_seen timestamptz,
  primary key (driver_id, id_norm)
);
create index if not exists driver_ids_norm_idx on driver_ids (id_norm);

create table if not exists driver_contacts (
  driver_id uuid not null references drivers(id) on delete cascade,
  email     text not null,
  name      text,
  primary key (driver_id, email)
);

create table if not exists trips (
  id            uuid primary key default gen_random_uuid(),
  trip_no       text not null unique,
  truck         text, trailer text, other_id text,
  vehicle_ids   text[] not null default '{}',
  km            int,
  driver_id     uuid references drivers(id) on delete set null,
  assign_status text not null default 'unassigned' check (assign_status in ('auto','manual','unassigned')),
  link_token    text not null unique default encode(gen_random_bytes(12), 'hex'),
  asked_at      timestamptz,
  dispo_email   text,
  hauler_email  text,
  raw_subject   text,
  raw_body      text,
  warnings      text[] not null default '{}',
  received_at   timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
alter table trips add column if not exists locked         boolean not null default false;  -- manuelt rettet: rutemail ændrer intet
alter table trips add column if not exists cmr_recipients text[];                          -- null = dispo_email
alter table trips add column if not exists prev_driver_id uuid references drivers(id) on delete set null;
alter table trips add column if not exists reassigned_at  timestamptz;

create table if not exists stops (
  id             uuid primary key default gen_random_uuid(),
  trip_id        uuid not null references trips(id) on delete cascade,
  seq            int  not null,
  name           text, street text, postal text, city text, country text,
  delivery_date  date,
  date_estimated boolean not null default false,
  time_from      time, time_to time,
  mark           text, comment text,
  unique (trip_id, seq)
);

create table if not exists shipments (
  id          uuid primary key default gen_random_uuid(),
  trip_id     uuid not null references trips(id) on delete cascade,
  stop_id     uuid references stops(id) on delete set null,
  ship_key    text not null,
  loading_ref text,
  pickup_name text, pickup_city text, loaded_date date,
  goods       jsonb,
  dest        text,
  status      text not null default 'missing',
  unique (trip_id, ship_key)
);
alter table shipments add column if not exists driver_id      uuid references drivers(id) on delete set null; -- flyttet til anden chauffør
alter table shipments add column if not exists prev_driver_id uuid references drivers(id) on delete set null;
alter table shipments add column if not exists moved_at       timestamptz;
alter table shipments drop constraint if exists shipments_status_check;
alter table shipments add constraint shipments_status_check
  check (status in ('missing','queued','sent','closed','cancelled'));   -- closed = lukket af dispo uden CMR

create table if not exists cmr_docs (
  id          uuid primary key default gen_random_uuid(),
  shipment_id uuid not null references shipments(id) on delete cascade,
  driver_id   uuid references drivers(id) on delete set null,
  kind        text not null check (kind in ('cmr','nosig')),
  files       text[] not null,
  recipients  text[] not null,
  reason      text, note text, gps text,
  status      text not null default 'pending' check (status in ('pending','sent','error')),
  attempts    int  not null default 0,
  error       text,
  created_at  timestamptz not null default now(),
  sent_at     timestamptz
);
alter table cmr_docs add column if not exists files_purged_at timestamptz;
alter table cmr_docs add column if not exists last_attempt_at timestamptz;
alter table cmr_docs add column if not exists client_id uuid unique;      -- telefonens id: samme indsendelse to gange = én CMR
create index if not exists cmr_docs_pending_idx on cmr_docs (status) where status = 'pending';

create table if not exists trip_log (                  -- alle ændringer på en tur
  id      bigint generated always as identity primary key,
  trip_id uuid not null references trips(id) on delete cascade,
  at      timestamptz not null default now(),
  actor   text not null,                               -- 'system', 'link', dispo-mail eller chauffør-navn
  action  text not null,
  details jsonb not null default '{}'
);
create index if not exists trip_log_trip_idx on trip_log (trip_id, at);

create table if not exists mail_outbox (               -- beskeder, Workeren sender
  id         bigint generated always as identity primary key,
  kind       text not null,
  to_emails  text[] not null,
  subject    text not null,
  body       text not null,
  status     text not null default 'pending' check (status in ('pending','sent','error')),
  attempts   int not null default 0,
  error      text,
  created_at timestamptz not null default now(),
  sent_at    timestamptz
);
alter table mail_outbox add column if not exists last_attempt_at timestamptz;
create index if not exists mail_outbox_pending_idx on mail_outbox (status) where status = 'pending';

-- ---------- Adgang -----------------------------------------------------

create or replace function is_dispatcher() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from dispatchers where email = lower(coalesce(auth.jwt() ->> 'email', '')))
$$;

create or replace function valid_driver_token(t text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from drivers where token = t and active)
$$;

alter table dispatchers     enable row level security;
alter table drivers         enable row level security;
alter table driver_ids      enable row level security;
alter table driver_contacts enable row level security;
alter table trips           enable row level security;
alter table stops           enable row level security;
alter table shipments       enable row level security;
alter table cmr_docs        enable row level security;
alter table trip_log        enable row level security;
alter table mail_outbox     enable row level security;

do $$
declare t text;
begin
  foreach t in array array['dispatchers','drivers','driver_ids','driver_contacts','trips','stops','shipments','cmr_docs','trip_log'] loop
    execute format('drop policy if exists dispo_all on %I', t);
    execute format('create policy dispo_all on %I for all to authenticated using (is_dispatcher()) with check (is_dispatcher())', t);
  end loop;
end $$;
-- mail_outbox: ingen policy = kun service-nøglen (Workeren)

-- ---------- Oversigt til dispo ----------------------------------------

drop view if exists missing_cmr;
create view missing_cmr with (security_invoker = true) as
select sh.id as shipment_id, tr.id as trip_id, tr.trip_no, tr.truck, tr.dispo_email, tr.locked,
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

create or replace function _log(p_trip uuid, p_actor text, p_action text, p_details jsonb default '{}')
returns void language sql security definer set search_path = public as $$
  insert into trip_log (trip_id, actor, action, details) values (p_trip, coalesce(p_actor, 'system'), p_action, coalesce(p_details, '{}'));
$$;

create or replace function _actor() returns text
language sql stable security definer set search_path = public as $$
  select coalesce(nullif(auth.jwt() ->> 'email', ''), 'system')
$$;

-- Besked til vognmand(ene) ved skift
create or replace function _notify_haulers(p_trip uuid, p_from uuid, p_to uuid, p_what text)
returns void language plpgsql security definer set search_path = public as $$
declare v_no text; v_to text[]; v_from text; v_new text;
begin
  select trip_no into v_no from trips where id = p_trip;
  select name into v_from from drivers where id = p_from;
  select name into v_new from drivers where id = p_to;
  select array_agg(distinct lower(hauler_email)) into v_to
    from drivers where id in (p_from, p_to) and coalesce(hauler_email, '') like '%@%';
  if coalesce(array_length(v_to, 1), 0) > 0 then
    insert into mail_outbox (kind, to_emails, subject, body)
    values ('reassigned', v_to, 'Tur ' || v_no || ': ændret chauffør',
            p_what || E'\n\nTur: ' || v_no || E'\nFra: ' || coalesce(v_from, '(ingen)') || E'\nTil: ' || coalesce(v_new, '(ingen)') ||
            E'\n\nÆndringen er lavet af disponenten i CMR-appen.');
  end if;
end $$;

-- Tildel hele turen. Lærer reg.nr. kun når turen var uden chauffør ("Hvem kører?").
create or replace function _assign(p_trip_id uuid, p_driver_id uuid, p_actor text, p_reason text default null, p_lock boolean default true)
returns void language plpgsql security definer set search_path = public as $$
declare v_old uuid; v_status text; v_truck text;
begin
  select driver_id, assign_status, norm_id(truck) into v_old, v_status, v_truck from trips where id = p_trip_id for update;
  if not found then raise exception 'Turen findes ikke'; end if;

  update trips
     set driver_id = p_driver_id,
         prev_driver_id = case when v_old is distinct from p_driver_id then v_old else prev_driver_id end,
         reassigned_at  = case when v_old is distinct from p_driver_id then now() else reassigned_at end,
         assign_status = case when p_driver_id is null then 'unassigned' else 'manual' end,
         locked = p_lock,
         updated_at = now()
   where id = p_trip_id;

  if v_status = 'unassigned' and p_driver_id is not null and v_truck <> '' then
    delete from driver_ids where id_norm = v_truck and source = 'learned' and driver_id <> p_driver_id;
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

-- ---------- RPC: indlæs rutemail (service-nøgle, kaldes af Workeren) ----

create or replace function ingest_trip(p jsonb, p_dispo_email text default null, p_hauler_email text default null,
                                       p_subject text default null, p_body text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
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
  v_new_ids := coalesce(array(select jsonb_array_elements_text(p #> '{vehicles,ids}')), '{}');
  select * into v_trip from trips where trip_no = p ->> 'tripNo';
  v_created := not found;

  -- Låst tur: intet ændres. Dispo får besked, hvis reg.nr. er ændret.
  if not v_created and v_trip.locked then
    perform _log(v_trip.id, 'system', 'mail_ignored_locked',
                 jsonb_build_object('vehicle_ids', v_new_ids, 'changed', v_new_ids is distinct from v_trip.vehicle_ids));
    if v_new_ids is distinct from v_trip.vehicle_ids and coalesce(v_trip.dispo_email, p_dispo_email) is not null then
      insert into mail_outbox (kind, to_emails, subject, body)
      values ('locked_changed', array[lower(coalesce(v_trip.dispo_email, p_dispo_email))],
              'Tur ' || v_trip.trip_no || ' er låst – ny rutemail med andet reg.nr.',
              'Der er kommet en ny rutemail for tur ' || v_trip.trip_no || ', men turen er låst, fordi den er rettet manuelt.' ||
              E'\n\nReg.nr. i turen: ' || array_to_string(v_trip.vehicle_ids, ', ') ||
              E'\nReg.nr. i den nye mail: ' || array_to_string(v_new_ids, ', ') ||
              E'\n\nÅbn turen i dispo-siden og lås den op, hvis den nye mail skal gælde.');
    end if;
    return jsonb_build_object('trip_id', v_trip.id, 'trip_no', v_trip.trip_no, 'created', false, 'locked', true,
                              'driver_id', v_trip.driver_id, 'assign_status', v_trip.assign_status,
                              'link_token', v_trip.link_token, 'asked_at', v_trip.asked_at);
  end if;

  insert into trips (trip_no, truck, trailer, other_id, vehicle_ids, km, dispo_email, hauler_email, raw_subject, raw_body, warnings)
  values (p ->> 'tripNo', p #>> '{vehicles,truck}', p #>> '{vehicles,trailer}', p #>> '{vehicles,other}',
          v_new_ids, (p ->> 'km')::int, lower(p_dispo_email), lower(p_hauler_email), p_subject, p_body,
          coalesce(array(select jsonb_array_elements_text(p -> 'warnings')), '{}'))
  on conflict (trip_no) do update set
     truck = excluded.truck, trailer = excluded.trailer, other_id = excluded.other_id,
     vehicle_ids = excluded.vehicle_ids, km = excluded.km,
     dispo_email = coalesce(excluded.dispo_email, trips.dispo_email),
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

  -- Find chauffør ud fra reg.nr. (turen er ikke låst)
  select array_agg(distinct d.driver_id) into v_ids
    from driver_ids d join drivers r on r.id = d.driver_id and r.active
   where d.id_norm = norm_id(v_trip.truck) and norm_id(v_trip.truck) <> '';
  if coalesce(array_length(v_ids, 1), 0) <> 1 then
    select array_agg(distinct d.driver_id) into v_ids
      from driver_ids d join drivers r on r.id = d.driver_id and r.active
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

  perform _log(v_trip.id, 'system', case when v_created then 'created' else 'updated' end,
               jsonb_build_object('vehicle_ids', v_trip.vehicle_ids, 'driver_id', v_driver,
                                  'shipments', jsonb_array_length(coalesce(p -> 'shipments', '[]'::jsonb)),
                                  'warnings', p -> 'warnings'));

  return jsonb_build_object(
    'trip_id', v_trip.id, 'trip_no', v_trip.trip_no, 'created', v_created, 'locked', false,
    'driver_id', v_driver, 'assign_status', case when v_driver is null then 'unassigned' else 'auto' end,
    'link_token', v_trip.link_token, 'asked_at', v_trip.asked_at,
    'shipments', (select count(*) from shipments where trip_id = v_trip.id and status <> 'cancelled'));
end $$;

-- ---------- RPC: chaufføren (anon + token) -----------------------------

create or replace function get_driver_data(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_d drivers%rowtype;
begin
  select * into v_d from drivers where token = p_token and active;
  if not found then raise exception 'Ugyldigt link' using errcode = '28000'; end if;

  return jsonb_build_object(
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
        where exists (select 1 from shipments x where x.trip_id = tr.id and coalesce(x.driver_id, tr.driver_id) = v_d.id)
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
declare v_d drivers%rowtype; v_id uuid; v_e text; v_rcpt text[]; v_trip uuid; v_ok boolean;
begin
  select * into v_d from drivers where token = p_token and active;
  if not found then raise exception 'Ugyldigt link' using errcode = '28000'; end if;
  if p_client_id is not null then                       -- gentaget indsendelse efter netværksfejl
    select id into v_id from cmr_docs where client_id = p_client_id and driver_id = v_d.id;
    if found then return v_id; end if;
  end if;

  -- Chaufføren må indsende for sine egne sendinger og i 7 dage for sendinger, der er flyttet fra ham
  select sh.trip_id,
         coalesce(sh.driver_id, tr.driver_id) = v_d.id
         or (sh.prev_driver_id = v_d.id and sh.moved_at > now() - interval '7 days')
         or (sh.driver_id is null and tr.prev_driver_id = v_d.id and tr.reassigned_at > now() - interval '7 days')
    into v_trip, v_ok
    from shipments sh join trips tr on tr.id = sh.trip_id
   where sh.id = p_shipment_id and sh.status in ('missing','queued');
  if not coalesce(v_ok, false) then raise exception 'Sendingen hører ikke til chaufføren'; end if;
  if coalesce(array_length(p_files, 1), 0) = 0 then raise exception 'Ingen filer'; end if;
  if exists (
    select 1 from unnest(p_files) as f(path)
     where f.path is null or split_part(f.path, '/', 1) <> p_token
       or split_part(f.path, '/', 2) <> p_shipment_id::text
       or not exists (select 1 from storage.objects o where o.bucket_id = 'cmr' and o.name = f.path)
  ) then raise exception 'Ugyldig filsti'; end if;
  select array_agg(distinct lower(trim(r))) into v_rcpt from unnest(p_recipients) r where trim(r) like '%_@_%._%';
  if coalesce(array_length(v_rcpt, 1), 0) = 0 then raise exception 'Ingen gyldige modtagere'; end if;

  insert into cmr_docs (shipment_id, driver_id, kind, files, recipients, reason, note, gps, client_id)
  values (p_shipment_id, v_d.id, p_kind, p_files, v_rcpt, p_reason, p_note, p_gps, p_client_id)
  returning id into v_id;

  update shipments set status = 'queued' where id = p_shipment_id and status in ('missing','queued');

  foreach v_e in array v_rcpt loop
    insert into driver_contacts (driver_id, email) values (v_d.id, v_e) on conflict do nothing;
  end loop;
  perform _log(v_trip, v_d.name, 'cmr_submitted', jsonb_build_object('shipment_id', p_shipment_id, 'kind', p_kind,
               'pages', array_length(p_files, 1), 'recipients', v_rcpt));
  return v_id;
end $$;

-- ---------- RPC: "Hvem kører?"-link (anon + hemmelig link_token) --------

create or replace function assign_link_info(p_link_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_t trips%rowtype;
begin
  select * into v_t from trips where link_token = p_link_token;
  if not found then raise exception 'Ugyldigt link'; end if;
  return jsonb_build_object(
    'tripNo', v_t.trip_no, 'truck', v_t.truck, 'assignStatus', v_t.assign_status,
    'driverName', (select name from drivers where id = v_t.driver_id),
    'firstStop', (select jsonb_build_object('city', city, 'date', delivery_date) from stops where trip_id = v_t.id order by seq limit 1),
    'drivers', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'hauler', hauler_name) order by name)
                          from drivers where active), '[]'::jsonb));
end $$;

create or replace function assign_by_link(p_link_token text, p_driver_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare v_trip uuid; v_no text;
begin
  select id, trip_no into v_trip, v_no from trips where link_token = p_link_token;
  if v_trip is null then raise exception 'Ugyldigt link'; end if;
  if not exists (select 1 from drivers where id = p_driver_id and active) then raise exception 'Ukendt chauffør'; end if;
  perform _assign(v_trip, p_driver_id, 'link', 'Valgt via "Hvem kører?"-mail', false);
  return v_no;
end $$;

-- ---------- RPC: dispo-siden (logget ind som disponent) -----------------

create or replace function _require_dispatcher() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_dispatcher() then raise exception 'Kun disponenter' using errcode = '42501'; end if;
end $$;

create or replace function assign_driver(p_trip_id uuid, p_driver_id uuid, p_reason text default null, p_lock boolean default true)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform _require_dispatcher();
  perform _assign(p_trip_id, p_driver_id, _actor(), p_reason, p_lock);
end $$;

-- Flyt udvalgte sendinger til en anden chauffør (fx nedbrud midt på turen). Låser turen.
create or replace function move_shipments(p_shipment_ids uuid[], p_driver_id uuid, p_reason text default null)
returns int language plpgsql security definer set search_path = public as $$
declare v_trip uuid; v_old uuid; v_n int := 0; r record;
begin
  perform _require_dispatcher();
  if not exists (select 1 from drivers where id = p_driver_id and active) then raise exception 'Ukendt chauffør'; end if;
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
  perform _require_dispatcher();
  select trip_id, delivery_date into v_trip, v_old from stops where id = p_stop_id;
  if v_trip is null then raise exception 'Stoppet findes ikke'; end if;
  update stops set delivery_date = p_date, date_estimated = false where id = p_stop_id;
  update trips set locked = true, updated_at = now() where id = v_trip;
  perform _log(v_trip, _actor(), 'stop_date_changed', jsonb_build_object('stop_id', p_stop_id, 'from', v_old, 'to', p_date));
end $$;

-- 'closed' = dispo lukker sendingen uden CMR · 'cancelled' = annulleret · 'missing' = åbn igen
create or replace function set_shipment_status(p_shipment_id uuid, p_status text, p_reason text default null) returns void
language plpgsql security definer set search_path = public as $$
declare v_trip uuid; v_old text;
begin
  perform _require_dispatcher();
  if p_status not in ('closed','cancelled','missing') then raise exception 'Ugyldig status'; end if;
  select trip_id, status into v_trip, v_old from shipments where id = p_shipment_id;
  if v_trip is null then raise exception 'Sendingen findes ikke'; end if;
  if v_old = 'sent' and p_status <> 'missing' then raise exception 'Sendingen har allerede en sendt CMR'; end if;
  update shipments set status = p_status where id = p_shipment_id;
  update trips set locked = true, updated_at = now() where id = v_trip;
  perform _log(v_trip, _actor(), 'shipment_status', jsonb_build_object('shipment_id', p_shipment_id, 'from', v_old, 'to', p_status, 'reason', p_reason));
end $$;

create or replace function set_trip_recipients(p_trip_id uuid, p_emails text[]) returns void
language plpgsql security definer set search_path = public as $$
declare v text[];
begin
  perform _require_dispatcher();
  select array_agg(distinct lower(trim(e))) into v from unnest(p_emails) e where trim(e) like '%_@_%._%';
  update trips set cmr_recipients = v, updated_at = now() where id = p_trip_id;
  if not found then raise exception 'Turen findes ikke'; end if;
  perform _log(p_trip_id, _actor(), 'recipients_changed', jsonb_build_object('recipients', v));
end $$;

create or replace function set_trip_lock(p_trip_id uuid, p_locked boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _require_dispatcher();
  update trips set locked = p_locked, updated_at = now() where id = p_trip_id;
  if not found then raise exception 'Turen findes ikke'; end if;
  perform _log(p_trip_id, _actor(), case when p_locked then 'locked' else 'unlocked' end, '{}');
end $$;

create or replace function new_driver_token(p_driver_id uuid) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v text := replace(gen_random_uuid()::text, '-', '') || left(replace(gen_random_uuid()::text, '-', ''), 4);
begin
  perform _require_dispatcher();
  update drivers set token = v where id = p_driver_id;
  if not found then raise exception 'Chaufføren findes ikke'; end if;
  return v;
end $$;

create or replace function set_driver_active(p_driver_id uuid, p_active boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _require_dispatcher();
  update drivers set active = p_active, deactivated_at = case when p_active then null else now() end where id = p_driver_id;
end $$;

create or replace function resend_cmr(p_cmr_id uuid, p_recipients text[] default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare c cmr_docs%rowtype; v_id uuid; v_trip uuid;
begin
  perform _require_dispatcher();
  select * into c from cmr_docs where id = p_cmr_id;
  if not found then raise exception 'CMR findes ikke'; end if;
  if c.files_purged_at is not null then raise exception 'Filerne er slettet efter slettefristen'; end if;
  insert into cmr_docs (shipment_id, driver_id, kind, files, recipients, reason, note, gps)
  values (c.shipment_id, c.driver_id, c.kind, c.files, coalesce(p_recipients, c.recipients), c.reason, c.note, c.gps)
  returning id into v_id;
  select trip_id into v_trip from shipments where id = c.shipment_id;
  perform _log(v_trip, _actor(), 'cmr_resend', jsonb_build_object('cmr_id', p_cmr_id, 'new_id', v_id));
  return v_id;
end $$;

-- ---------- RPC: læsning til dispo-siden ---------------------------------

create or replace function dispo_me() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('email', lower(auth.jwt() ->> 'email'), 'isDispatcher', is_dispatcher(),
                            'name', (select name from dispatchers where email = lower(auth.jwt() ->> 'email')));
$$;

create or replace function dispo_overview() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_dispatcher();
  return jsonb_build_object(
    'missing', coalesce((select jsonb_agg(to_jsonb(m) order by m.days_late desc, m.delivery_date, m.trip_no, m.stop_seq)
                           from missing_cmr m), '[]'::jsonb),
    'unassigned', coalesce((select jsonb_agg(jsonb_build_object(
                     'id', t.id, 'tripNo', t.trip_no, 'truck', t.truck, 'vehicleIds', t.vehicle_ids, 'receivedAt', t.received_at,
                     'askedAt', t.asked_at, 'firstDate', (select min(delivery_date) from stops where trip_id = t.id),
                     'open', (select count(*) from shipments where trip_id = t.id and status in ('missing','queued')))
                     order by t.received_at desc)
                     from trips t where t.driver_id is null
                      and exists (select 1 from shipments s where s.trip_id = t.id and s.status in ('missing','queued')
                                  and s.driver_id is null)), '[]'::jsonb),
    'errors', coalesce((select jsonb_agg(jsonb_build_object(
                     'id', c.id, 'tripId', t.id, 'tripNo', t.trip_no, 'loadingRef', sh.loading_ref, 'error', c.error,
                     'recipients', c.recipients, 'createdAt', c.created_at) order by c.created_at desc)
                     from cmr_docs c join shipments sh on sh.id = c.shipment_id join trips t on t.id = sh.trip_id
                    where c.status = 'error' and sh.status = 'queued'), '[]'::jsonb),
    'sentToday', (select count(*) from cmr_docs where status = 'sent' and sent_at > date_trunc('day', now())),
    'now', now());
end $$;

create or replace function dispo_trips(p_search text default null, p_scope text default 'open') returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare q text := nullif(norm_id(p_search), '');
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
      where (p_scope = 'all' or exists (select 1 from shipments s where s.trip_id = t.id and s.status in ('missing','queued')))
        and (q is null or norm_id(t.trip_no) like '%' || q || '%' or exists (select 1 from unnest(t.vehicle_ids) v where v like '%' || q || '%')
             or norm_id(d.name) like '%' || q || '%'
             or exists (select 1 from shipments s where s.trip_id = t.id and norm_id(s.loading_ref) like '%' || q || '%'))
      limit 300) z), '[]'::jsonb);
end $$;

create or replace function dispo_trip(p_trip_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare t trips%rowtype;
begin
  perform _require_dispatcher();
  select * into t from trips where id = p_trip_id;
  if not found then raise exception 'Turen findes ikke'; end if;
  return jsonb_build_object(
    'id', t.id, 'tripNo', t.trip_no, 'truck', t.truck, 'trailer', t.trailer, 'otherId', t.other_id, 'vehicleIds', t.vehicle_ids,
    'km', t.km, 'locked', t.locked, 'assignStatus', t.assign_status, 'askedAt', t.asked_at,
    'dispoEmail', t.dispo_email, 'haulerEmail', t.hauler_email, 'receivedAt', t.received_at, 'updatedAt', t.updated_at,
    'recipients', to_jsonb(coalesce(t.cmr_recipients, array_remove(array[t.dispo_email], null))),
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
      order by d.active desc, d.hauler_name nulls last, d.name) from drivers d), '[]'::jsonb);
end $$;

create or replace function save_driver(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid := nullif(p ->> 'id', '')::uuid;
begin
  perform _require_dispatcher();
  if coalesce(trim(p ->> 'name'), '') = '' then raise exception 'Navn mangler'; end if;
  if v is null then
    insert into drivers (name, phone, lang, hauler_name, hauler_email)
    values (trim(p ->> 'name'), nullif(trim(p ->> 'phone'), ''), coalesce(nullif(p ->> 'lang', ''), 'en'),
            nullif(trim(p ->> 'haulerName'), ''), nullif(lower(trim(p ->> 'haulerEmail')), ''))
    returning id into v;
  else
    update drivers set name = trim(p ->> 'name'), phone = nullif(trim(p ->> 'phone'), ''),
           lang = coalesce(nullif(p ->> 'lang', ''), lang), hauler_name = nullif(trim(p ->> 'haulerName'), ''),
           hauler_email = nullif(lower(trim(p ->> 'haulerEmail')), '')
     where id = v;
    if not found then raise exception 'Chaufføren findes ikke'; end if;
  end if;
  return v;
end $$;

create or replace function add_driver_id(p_driver_id uuid, p_id text, p_kind text default 'truck') returns text
language plpgsql security definer set search_path = public as $$
declare v text := norm_id(p_id);
begin
  perform _require_dispatcher();
  if v = '' then raise exception 'Reg.nr. mangler'; end if;
  insert into driver_ids (driver_id, id_norm, kind, source) values (p_driver_id, v, coalesce(p_kind, 'truck'), 'manual')
  on conflict (driver_id, id_norm) do update set kind = excluded.kind, source = 'manual';
  return v;
end $$;

create or replace function remove_driver_id(p_driver_id uuid, p_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _require_dispatcher();
  delete from driver_ids where driver_id = p_driver_id and id_norm = norm_id(p_id);
end $$;

create or replace function delete_driver(p_driver_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _require_dispatcher();
  if exists (select 1 from drivers where id = p_driver_id and active) then raise exception 'Deaktivér chaufføren først'; end if;
  delete from drivers where id = p_driver_id;
end $$;

-- ---------- RPC: Workeren (service-nøgle) -------------------------------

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
    perform _log(v_trip.id, 'system', 'cmr_sent', jsonb_build_object('cmr_id', p_id));
  else
    perform _log(v_trip.id, 'system', 'cmr_send_failed', jsonb_build_object('cmr_id', p_id, 'error', p_error, 'final', c.status = 'error'));
    if c.status = 'error' and v_trip.dispo_email is not null then
      insert into mail_outbox (kind, to_emails, subject, body)
      values ('cmr_failed', array[v_trip.dispo_email], 'CMR kunne ikke sendes · tur ' || v_trip.trip_no || coalesce(' · ref ' || v_ref, ''),
              'Chaufføren har indsendt en CMR, men mailen kunne ikke sendes efter 3 forsøg.' ||
              E'\n\nTur: ' || v_trip.trip_no || coalesce(E'\nLoading ref: ' || v_ref, '') ||
              E'\nModtagere: ' || array_to_string(c.recipients, ', ') || E'\nFejl: ' || coalesce(p_error, '?') ||
              E'\n\nRet modtagerne og tryk "Send igen" på turen i dispo-siden.');
    end if;
  end if;
end $$;

create or replace function mark_mail_sent(p_id bigint, p_ok boolean, p_error text default null) returns void
language sql security definer set search_path = public as $$
  update mail_outbox set
     attempts = attempts + case when p_ok then 0 else 1 end,
     last_attempt_at = now(),
     status   = case when p_ok then 'sent' when attempts + 1 >= 3 then 'error' else 'pending' end,
     sent_at  = case when p_ok then now() end,
     error    = case when p_ok then null else p_error end
   where id = p_id;
$$;

-- Data til CMR-mails, der venter på at blive sendt
create or replace function pending_cmr(p_limit int default 5) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x ->> 'created_at'), '[]'::jsonb) from (
    select jsonb_build_object(
      'id', c.id, 'kind', c.kind, 'files', c.files, 'recipients', c.recipients, 'reason', c.reason, 'note', c.note,
      'gps', c.gps, 'attempts', c.attempts, 'created_at', c.created_at,
      'trip', jsonb_build_object('no', tr.trip_no, 'truck', tr.truck, 'trailer', tr.trailer, 'dispo_email', tr.dispo_email),
      'stop', jsonb_build_object('seq', st.seq, 'name', st.name, 'postal', st.postal, 'city', st.city, 'date', st.delivery_date),
      'shipment', jsonb_build_object('loading_ref', sh.loading_ref, 'pickup_name', sh.pickup_name, 'pickup_city', sh.pickup_city,
                                     'dest', sh.dest, 'goods', sh.goods),
      'driver', jsonb_build_object('name', dr.name, 'hauler', dr.hauler_name)) as x
    from cmr_docs c
    join shipments sh   on sh.id = c.shipment_id
    join trips tr       on tr.id = sh.trip_id
    left join stops st  on st.id = sh.stop_id
    left join drivers dr on dr.id = c.driver_id
    where c.status = 'pending'
      and (c.attempts = 0 or c.last_attempt_at < now() - make_interval(mins => 5 * c.attempts))   -- vent 5, 10 min.
    order by c.created_at
    limit p_limit) q;
$$;

create or replace function pending_mail(p_limit int default 10) returns setof mail_outbox
language sql stable security definer set search_path = public as $$
  select * from mail_outbox
   where status = 'pending' and (attempts = 0 or last_attempt_at < now() - make_interval(mins => 5 * attempts))
   order by id limit p_limit;
$$;

-- "Hvem kører?"-mail til dispo, når reg.nr. er ukendt. Sendes kun én gang pr. tur.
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
    into v_list from drivers d where d.active;
  insert into mail_outbox (kind, to_emails, subject, body)
  values ('who_drives', array[t.dispo_email],
          'Hvem kører tur ' || t.trip_no || '? (' || coalesce(nullif(array_to_string(t.vehicle_ids, ' / '), ''), 'intet reg.nr.') || ')',
          'Appen kender ikke reg.nr. ' || coalesce(nullif(array_to_string(t.vehicle_ids, ' / '), ''), '(mangler)') ||
          ' på tur ' || t.trip_no || E'.\nKlik på chaufføren, der kører turen. Appen husker bilen til næste gang.\n\n' ||
          coalesce(v_list, '(Der er ingen aktive chauffører endnu)') ||
          E'\n\nNy chauffør eller andet valg: ' || p_app_url || 'dispo.html#tur-' || t.id);
  update trips set asked_at = now() where id = t.id;
  perform _log(t.id, 'system', 'who_drives_sent', jsonb_build_object('to', t.dispo_email));
  return true;
end $$;

-- Daglig oversigt til hver disponent over CMR'er, der mangler mindst 1 dag efter levering. Én pr. dag.
create or replace function queue_digest(p_app_url text, p_tz text default 'Europe/Copenhagen') returns int
language plpgsql security definer set search_path = public as $$
declare r record; v_n int := 0; v_today date := (now() at time zone p_tz)::date;
begin
  for r in
    select m.dispo_email, count(*) as n,
           string_agg('• Tur ' || m.trip_no || ' · stop ' || coalesce(m.stop_seq::text, '?') || ' ' || coalesce(m.stop_city, '') ||
                      ' · ' || coalesce(to_char(m.delivery_date, 'DD.MM'), '?') || ' (' || m.days_late || case when m.days_late = 1 then ' dag)' else ' dage)' end ||
                      ' · ' || coalesce(m.driver_name, 'ingen chauffør') ||
                      coalesce(' · ref ' || m.loading_ref, '') ||
                      case when m.status = 'queued' then ' · CMR modtaget, men ikke sendt endnu' else '' end,
                      E'\n' order by m.days_late desc, m.trip_no, m.stop_seq) as lines
      from missing_cmr m
     where m.days_late >= 1 and m.dispo_email is not null
     group by m.dispo_email
  loop
    if not exists (select 1 from mail_outbox o where o.kind = 'digest' and o.to_emails = array[r.dispo_email]
                    and (o.created_at at time zone p_tz)::date = v_today) then
      insert into mail_outbox (kind, to_emails, subject, body)
      values ('digest', array[r.dispo_email], 'CMR mangler: ' || r.n || ' sending' || case when r.n = 1 then '' else 'er' end,
              E'Disse sendinger mangler stadig CMR mindst 1 dag efter levering:\n\n' || r.lines ||
              E'\n\nÅbn oversigten: ' || p_app_url || 'dispo.html#oversigt');
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end $$;

-- Oprydning (GDPR). Fristerne er forslag – speditøren fastsætter dem i databehandleraftalen.
create or replace function files_to_purge(p_days int default 30) returns table (cmr_id uuid, files text[])
language sql stable security definer set search_path = public as $$
  select c.id, c.files from cmr_docs c
   where c.files_purged_at is null
     and ((c.status = 'sent'  and c.sent_at    < now() - make_interval(days => p_days))
       or (c.status = 'error' and c.created_at < now() - make_interval(days => p_days)))
     and not exists (select 1 from cmr_docs n where n.files && c.files and n.status = 'pending')
   limit 200;
$$;

create or replace function mark_files_purged(p_ids uuid[]) returns void
language sql security definer set search_path = public as $$
  update cmr_docs set files_purged_at = now() where id = any (p_ids);
$$;

create or replace function purge_old_data(p_trip_days int default 90, p_raw_days int default 7, p_driver_days int default 90)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_raw int; v_trips int; v_drivers int; v_mail int;
begin
  update trips set raw_body = null, raw_subject = null
   where raw_body is not null and received_at < now() - make_interval(days => p_raw_days);
  get diagnostics v_raw = row_count;

  delete from trips t
   where t.updated_at < now() - make_interval(days => p_trip_days)
     and not exists (select 1 from shipments s where s.trip_id = t.id and s.status in ('missing','queued'))
     and not exists (select 1 from cmr_docs c join shipments s on s.id = c.shipment_id
                      where s.trip_id = t.id and (c.files_purged_at is null or c.sent_at > now() - make_interval(days => p_trip_days)));
  get diagnostics v_trips = row_count;

  delete from drivers where not active and deactivated_at < now() - make_interval(days => p_driver_days);
  get diagnostics v_drivers = row_count;

  delete from mail_outbox where status <> 'pending' and created_at < now() - interval '30 days';
  get diagnostics v_mail = row_count;

  return jsonb_build_object('raw_cleared', v_raw, 'trips_deleted', v_trips, 'drivers_deleted', v_drivers, 'mails_deleted', v_mail);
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
       'dispo_me','dispo_overview','dispo_trips','dispo_trip','dispo_drivers','save_driver','add_driver_id','remove_driver_id','delete_driver')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;

grant execute on function norm_id(text)                to anon, authenticated, service_role;
grant execute on function is_dispatcher()              to anon, authenticated, service_role;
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
grant execute on function dispo_overview()                            to authenticated;
grant execute on function dispo_trips(text, text)                     to authenticated;
grant execute on function dispo_trip(uuid)                            to authenticated;
grant execute on function dispo_drivers()                             to authenticated;
grant execute on function save_driver(jsonb)                          to authenticated;
grant execute on function add_driver_id(uuid, text, text)             to authenticated;
grant execute on function remove_driver_id(uuid, text)                to authenticated;
grant execute on function delete_driver(uuid)                         to authenticated;
grant execute on function ingest_trip(jsonb, text, text, text, text)  to service_role;
grant execute on function mark_cmr_sent(uuid, boolean, text)          to service_role;
grant execute on function mark_mail_sent(bigint, boolean, text)       to service_role;
grant execute on function files_to_purge(int)                         to service_role;
grant execute on function mark_files_purged(uuid[])                   to service_role;
grant execute on function purge_old_data(int, int, int)               to service_role;
grant execute on function pending_cmr(int)                            to service_role;
grant execute on function pending_mail(int)                           to service_role;
grant execute on function queue_who_drives(uuid, text)                to service_role;
grant execute on function queue_digest(text, text)                    to service_role;
grant select on missing_cmr to authenticated, service_role;
grant select on public.dispatchers to authenticated;

-- The upload permission covers the same current and previous drivers as submit_cmr.
create or replace function can_upload_cmr(p_token text, p_shipment text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from shipments sh join trips tr on tr.id = sh.trip_id
      join drivers d on d.token = p_token and d.active
     where sh.id = case when p_shipment ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then p_shipment::uuid end
       and sh.status in ('missing','queued')
       and (coalesce(sh.driver_id, tr.driver_id) = d.id
           or (sh.prev_driver_id = d.id and sh.moved_at > now() - interval '7 days')
           or (sh.driver_id is null and tr.prev_driver_id = d.id and tr.reassigned_at > now() - interval '7 days'))
  )
$$;
revoke all on function can_upload_cmr(text, text) from public, anon, authenticated;
grant execute on function can_upload_cmr(text, text) to anon, authenticated;
