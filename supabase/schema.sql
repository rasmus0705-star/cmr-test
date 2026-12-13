-- =====================================================================
-- CMR-app · test v1 · Supabase-skema
-- Kør i Supabase: SQL Editor → indsæt hele filen → Run. Kør derefter storage.sql.
-- Filen kan køres igen (idempotent for tabeller og funktioner).
-- =====================================================================

create extension if not exists pgcrypto;
set search_path = public, extensions;

-- ---------- Hjælpefunktioner ----------------------------------------

-- Ensret køretøjs-ID: store bogstaver, kun A-Z og 0-9  ("ab-12 345" -> "AB12345")
create or replace function norm_id(t text) returns text
language sql immutable as $$ select regexp_replace(upper(coalesce(t, '')), '[^A-Z0-9]', '', 'g') $$;

-- ---------- Tabeller --------------------------------------------------

create table if not exists dispatchers (            -- må logge ind på dispo-siden
  email text primary key check (email = lower(email)),
  name  text not null
);

create table if not exists drivers (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  phone        text,
  lang         text not null default 'en' check (lang in ('da','en','pl','lt','lv','ro','bg','uk','ru')),
  hauler_name  text,                                  -- vognmand
  hauler_email text,
  token        text not null unique default encode(gen_random_bytes(18), 'hex'),  -- personligt link
  active       boolean not null default true,
  created_at   timestamptz not null default now()
);

create table if not exists driver_ids (               -- reg.nr. og andre ID'er pr. chauffør
  driver_id uuid not null references drivers(id) on delete cascade,
  id_norm   text not null check (id_norm ~ '^[A-Z0-9]+$'),
  kind      text not null default 'truck'  check (kind in ('truck','trailer','other')),
  source    text not null default 'manual' check (source in ('manual','learned')),
  last_seen timestamptz,
  primary key (driver_id, id_norm)
);
create index if not exists driver_ids_norm_idx on driver_ids (id_norm);

create table if not exists driver_contacts (          -- chaufførens gemte modtagere
  driver_id uuid not null references drivers(id) on delete cascade,
  email     text not null,
  name      text,
  primary key (driver_id, email)
);

create table if not exists trips (                    -- én rutemail = én tur (turnr. = chartek nr.)
  id            uuid primary key default gen_random_uuid(),
  trip_no       text not null unique,
  truck         text,
  trailer       text,
  other_id      text,
  vehicle_ids   text[] not null default '{}',         -- ensrettede ID'er fra mailen
  km            int,
  driver_id     uuid references drivers(id) on delete set null,
  assign_status text not null default 'unassigned' check (assign_status in ('auto','manual','unassigned')),
  link_token    text not null unique default encode(gen_random_bytes(12), 'hex'),  -- "Hvem kører?"-knapper
  asked_at      timestamptz,                          -- hvornår dispo blev spurgt "Hvem kører?"
  dispo_email   text,                                 -- afsender af den videresendte mail
  hauler_email  text,                                 -- modtager af den videresendte mail
  raw_subject   text,
  raw_body      text,
  warnings      text[] not null default '{}',
  received_at   timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table if not exists stops (                    -- én Delivery-blok = ét stop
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

create table if not exists shipments (                -- én Cargo-linje = én sending = én CMR
  id          uuid primary key default gen_random_uuid(),
  trip_id     uuid not null references trips(id) on delete cascade,
  stop_id     uuid references stops(id) on delete set null,
  ship_key    text not null,                          -- Loading ref, ellers afsender>destination
  loading_ref text,
  pickup_name text, pickup_city text, loaded_date date,
  goods       jsonb,
  dest        text,
  status      text not null default 'missing' check (status in ('missing','queued','sent','cancelled')),
  unique (trip_id, ship_key)
);

create table if not exists cmr_docs (                 -- én indsendelse fra chaufføren
  id          uuid primary key default gen_random_uuid(),
  shipment_id uuid not null references shipments(id) on delete cascade,
  driver_id   uuid references drivers(id) on delete set null,
  kind        text not null check (kind in ('cmr','nosig')),
  files       text[] not null,                        -- stier i storage-bucket "cmr"
  recipients  text[] not null,
  reason      text, note text, gps text,
  status      text not null default 'pending' check (status in ('pending','sent','error')),
  attempts    int  not null default 0,
  error       text,
  created_at  timestamptz not null default now(),
  sent_at     timestamptz,
  page_count  int,
  delivered_at timestamptz
);
alter table cmr_docs add column if not exists page_count int;
alter table cmr_docs add column if not exists delivered_at timestamptz;
create index if not exists cmr_docs_shipment_idx on cmr_docs (shipment_id);
create index if not exists cmr_docs_pending_idx on cmr_docs (status) where status = 'pending';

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

-- Disponenter (logget ind via Supabase Auth med en mail fra "dispatchers") må alt.
-- Chauffører har ingen direkte tabeladgang – kun funktionerne nedenfor.
do $$
declare t text;
begin
  foreach t in array array['dispatchers','drivers','driver_ids','driver_contacts','trips','stops','shipments','cmr_docs'] loop
    execute format('drop policy if exists dispo_all on %I', t);
    execute format('create policy dispo_all on %I for all to authenticated using (is_dispatcher()) with check (is_dispatcher())', t);
  end loop;
end $$;

-- ---------- Oversigt til dispo ----------------------------------------

create or replace view missing_cmr with (security_invoker = true) as
select sh.id as shipment_id, tr.id as trip_id, tr.trip_no, tr.truck, tr.dispo_email,
       dr.name as driver_name, dr.hauler_name,
       st.seq as stop_seq, st.name as stop_name, st.city as stop_city,
       st.delivery_date, st.date_estimated,
       sh.loading_ref, sh.pickup_city, sh.status,
       greatest(0, (now() at time zone 'Europe/Copenhagen')::date - st.delivery_date) as days_late
from shipments sh
join trips tr        on tr.id = sh.trip_id
left join stops st   on st.id = sh.stop_id
left join drivers dr on dr.id = tr.driver_id
where sh.status in ('missing','queued');

-- ---------- Intern: tildel chauffør og lær reg.nr. --------------------

create or replace function _assign(p_trip_id uuid, p_driver_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_truck text;
begin
  update trips
     set driver_id = p_driver_id,
         assign_status = case when p_driver_id is null then 'unassigned' else 'manual' end,
         updated_at = now()
   where id = p_trip_id
  returning norm_id(truck) into v_truck;
  if not found then raise exception 'Turen findes ikke'; end if;

  -- Lær trækkerens reg.nr. Seneste valg vinder over tidligere lærte koblinger.
  if p_driver_id is not null and v_truck <> '' then
    delete from driver_ids where id_norm = v_truck and source = 'learned' and driver_id <> p_driver_id;
    insert into driver_ids (driver_id, id_norm, kind, source, last_seen)
    values (p_driver_id, v_truck, 'truck', 'learned', now())
    on conflict (driver_id, id_norm) do update set last_seen = now();
  end if;
end $$;

-- ---------- RPC: indlæs rutemail (kaldes af Apps Script med service-nøgle) ----

-- p = output fra parseDiver(). Opretter eller opdaterer tur, stop og sendinger og finder chauffør.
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
begin
  if coalesce(p ->> 'tripNo', '') = '' then raise exception 'tripNo mangler'; end if;
  v_created := not exists (select 1 from trips where trip_no = p ->> 'tripNo');

  insert into trips (trip_no, truck, trailer, other_id, vehicle_ids, km, dispo_email, hauler_email, raw_subject, raw_body, warnings)
  values (p ->> 'tripNo', p #>> '{vehicles,truck}', p #>> '{vehicles,trailer}', p #>> '{vehicles,other}',
          coalesce(array(select jsonb_array_elements_text(p #> '{vehicles,ids}')), '{}'),
          (p ->> 'km')::int, lower(p_dispo_email), lower(p_hauler_email), p_subject, p_body,
          coalesce(array(select jsonb_array_elements_text(p -> 'warnings')), '{}'))
  on conflict (trip_no) do update set
     truck = excluded.truck, trailer = excluded.trailer, other_id = excluded.other_id,
     vehicle_ids = excluded.vehicle_ids, km = excluded.km,
     dispo_email = coalesce(excluded.dispo_email, trips.dispo_email),
     hauler_email = coalesce(excluded.hauler_email, trips.hauler_email),
     raw_subject = excluded.raw_subject, raw_body = excluded.raw_body,
     warnings = excluded.warnings, updated_at = now()
  returning * into v_trip;

  -- Stop (nøgle: turen + rækkefølge)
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

  -- Sendinger (nøgle: turen + ship_key). Status bevares ved opdatering.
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
  -- Sendinger der er forsvundet fra ruten og ikke er sendt -> annulleret
  update shipments set status = 'cancelled'
   where trip_id = v_trip.id and status = 'missing' and not (ship_key = any (v_keys));

  -- Find chauffør (ikke hvis dispo har valgt manuelt)
  if v_trip.assign_status <> 'manual' then
    select array_agg(distinct d.driver_id) into v_ids
      from driver_ids d join drivers r on r.id = d.driver_id and r.active
     where d.id_norm = norm_id(v_trip.truck) and norm_id(v_trip.truck) <> '';
    if coalesce(array_length(v_ids, 1), 0) <> 1 then
      select array_agg(distinct d.driver_id) into v_ids
        from driver_ids d join drivers r on r.id = d.driver_id and r.active
       where d.id_norm = any (v_trip.vehicle_ids);
    end if;
    v_driver := case when coalesce(array_length(v_ids, 1), 0) = 1 then v_ids[1] end;
    update trips set driver_id = v_driver,
                     assign_status = case when v_driver is null then 'unassigned' else 'auto' end
     where id = v_trip.id;
    if v_driver is not null then
      update driver_ids set last_seen = now() where driver_id = v_driver and id_norm = any (v_trip.vehicle_ids);
    end if;
  else
    v_driver := v_trip.driver_id;
  end if;

  return jsonb_build_object(
    'trip_id', v_trip.id, 'trip_no', v_trip.trip_no, 'created', v_created,
    'driver_id', v_driver, 'assign_status', (select assign_status from trips where id = v_trip.id),
    'link_token', v_trip.link_token, 'asked_at', v_trip.asked_at,
    'shipments', (select count(*) from shipments where trip_id = v_trip.id and status <> 'cancelled'));
end $$;

-- ---------- RPC: chaufføren (kaldes fra PWA med anon-nøgle + token) -----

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
                 'dispoEmail', tr.dispo_email, 'haulerEmail', tr.hauler_email,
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
                          where sh.trip_id = tr.id and sh.status <> 'cancelled'), '[]'::jsonb)
               ) as t
        from trips tr
        where tr.driver_id = v_d.id
          and (exists (select 1 from shipments x where x.trip_id = tr.id and x.status in ('missing','queued'))
               or tr.updated_at > now() - interval '14 days'
               or exists (select 1 from cmr_docs c join shipments sh on sh.id = c.shipment_id
                          where sh.trip_id = tr.id and c.sent_at > now() - interval '14 days'))
      ) q), '[]'::jsonb)
  );
end $$;

-- Remove the earlier arity to keep PostgREST resolution unambiguous after upgrade.
drop function if exists submit_cmr(text, uuid, text, text[], text[], text, text, text);
create or replace function submit_cmr(p_token text, p_shipment_id uuid, p_kind text, p_files text[], p_recipients text[],
                                      p_reason text default null, p_note text default null, p_gps text default null,
                                      p_page_count int default null, p_delivered_at timestamptz default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_d uuid; v_id uuid; v_e text; v_rcpt text[]; v_status text;
begin
  select id into v_d from drivers where token = p_token and active;
  if v_d is null then raise exception 'Ugyldigt link' using errcode = '28000'; end if;
  select sh.status into v_status
    from trips tr join shipments sh on sh.trip_id = tr.id
   where sh.id = p_shipment_id and tr.driver_id = v_d
   for share of tr;
  if not found then raise exception 'Sendingen hører ikke til chaufføren' using errcode = '42501'; end if;

  select status into v_status from shipments where id = p_shipment_id for update;
  select id into v_id from cmr_docs
   where shipment_id = p_shipment_id and driver_id = v_d and files = p_files;
  if found then return v_id; end if;
  if v_status <> 'missing' then
    raise exception 'Sendingen er allerede indsendt eller annulleret' using errcode = '23505';
  end if;
  if not coalesce(p_kind in ('cmr', 'nosig'), false) or coalesce(cardinality(p_files), 0) not between 1 and 20
     or (p_kind = 'cmr' and cardinality(p_files) <> 1)
     or (p_kind = 'nosig' and not coalesce(p_reason in ('r1','r2','r3','r4'), false)) then
    raise exception 'Ugyldige bilag eller årsag' using errcode = '22023';
  end if;
  if exists (
    select 1 from unnest(p_files) as f(path)
    where f.path is null
       or f.path !~ ('^' || p_token || '/' || p_shipment_id || '/[0-9a-f-]{36}' ||
                     case when p_kind = 'cmr' then '[.]pdf$' else '[.]jpg$' end)
       or not exists (select 1 from storage.objects o where o.bucket_id = 'cmr' and o.name = f.path)
  ) then raise exception 'Ugyldig eller manglende fil' using errcode = '22023'; end if;
  select array_agg(distinct lower(trim(r))) into v_rcpt
    from unnest(p_recipients) r where trim(r) ~ '^[^@,;[:space:]]+@[^@,;[:space:]]+[.][^@,;[:space:]]+$';
  if coalesce(cardinality(v_rcpt), 0) not between 1 and 10 then
    raise exception 'Vælg mellem 1 og 10 gyldige modtagere' using errcode = '22023';
  end if;

  insert into cmr_docs (shipment_id, driver_id, kind, files, recipients, reason, note, gps, page_count, delivered_at)
  values (p_shipment_id, v_d, p_kind, p_files, v_rcpt, p_reason, left(p_note, 4000), p_gps, p_page_count, p_delivered_at)
  returning id into v_id;

  update shipments set status = 'queued' where id = p_shipment_id;
  foreach v_e in array v_rcpt loop
    insert into driver_contacts (driver_id, email) values (v_d, v_e) on conflict do nothing;
  end loop;
  return v_id;
end $$;

-- ---------- RPC: "Hvem kører?"-knap i mail (anon, beskyttet af link_token) ----

create or replace function assign_by_link(p_link_token text, p_driver_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare v_trip uuid; v_no text;
begin
  select id, trip_no into v_trip, v_no from trips where link_token = p_link_token;
  if v_trip is null then raise exception 'Ugyldigt link'; end if;
  if not exists (select 1 from drivers where id = p_driver_id and active) then raise exception 'Ukendt chauffør'; end if;
  -- Lock and consume the one-time link only after a deliberate confirmation.
  update trips set link_token = replace(gen_random_uuid()::text, '-', '')
    where id = v_trip and link_token = p_link_token and assign_status = 'unassigned';
  if not found then raise exception 'Linket er brugt, eller turen er allerede tildelt'; end if;
  perform _assign(v_trip, p_driver_id);
  return v_no;
end $$;

-- ---------- RPC: dispo-siden (logget ind) -----------------------------

create or replace function assign_driver(p_trip_id uuid, p_driver_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_dispatcher() then raise exception 'Kun disponenter' using errcode = '42501'; end if;
  if p_driver_id is not null and not exists (select 1 from drivers where id = p_driver_id and active) then
    raise exception 'Ukendt eller inaktiv chauffør';
  end if;
  perform _assign(p_trip_id, p_driver_id);
end $$;

-- ---------- RPC: Apps Script markerer afsendelse ----------------------

create or replace function mark_cmr_sent(p_id uuid, p_ok boolean, p_error text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  update cmr_docs set
     attempts = attempts + case when p_ok then 0 else 1 end,
     status   = case when p_ok then 'sent' when attempts + 1 >= 3 then 'error' else 'pending' end,
     sent_at  = case when p_ok then now() end,
     error    = case when p_ok then null else p_error end
   where id = p_id and status = 'pending';
  if not found then return; end if;
  if p_ok then
    update shipments set status = 'sent' where id = (select shipment_id from cmr_docs where id = p_id);
  end if;
end $$;

-- ---------- Rettigheder ----------------------------------------------

-- Supabase giver som standard anon/authenticated adgang til nye funktioner – det fjernes her
revoke all on function norm_id(text), is_dispatcher(), valid_driver_token(text), _assign(uuid, uuid),
  ingest_trip(jsonb, text, text, text, text), get_driver_data(text),
  submit_cmr(text, uuid, text, text[], text[], text, text, text, int, timestamptz), assign_by_link(text, uuid),
  assign_driver(uuid, uuid), mark_cmr_sent(uuid, boolean, text) from public, anon, authenticated;

grant execute on function norm_id(text)                to anon, authenticated, service_role;
grant execute on function is_dispatcher()              to anon, authenticated, service_role;   -- bruges i RLS
grant execute on function valid_driver_token(text)     to anon, authenticated, service_role;   -- bruges i storage-policy
grant execute on function get_driver_data(text)        to anon, authenticated;
grant execute on function submit_cmr(text, uuid, text, text[], text[], text, text, text, int, timestamptz) to anon, authenticated;
grant execute on function assign_by_link(text, uuid)   to anon, authenticated;
grant execute on function assign_driver(uuid, uuid)    to authenticated;
grant execute on function ingest_trip(jsonb, text, text, text, text) to service_role;
grant execute on function mark_cmr_sent(uuid, boolean, text)         to service_role;
grant select on missing_cmr to authenticated;

-- Explicit Data API privileges. The authenticated role remains restricted by RLS.
revoke all on dispatchers, drivers, driver_ids, driver_contacts, trips, stops, shipments, cmr_docs, missing_cmr from anon;
grant select on dispatchers, drivers, driver_ids, driver_contacts, trips, stops, shipments, cmr_docs to authenticated;
grant select on drivers, trips, stops, shipments, cmr_docs, missing_cmr to service_role;
grant update (asked_at) on trips to service_role;

create or replace function preview_assignment(p_link_token text, p_driver_id uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('tripNo', t.trip_no, 'driver', d.name)
    from trips t cross join drivers d
   where t.link_token = p_link_token and t.assign_status = 'unassigned' and d.id = p_driver_id and d.active
$$;

create or replace function save_driver(p_id uuid, p_driver jsonb, p_ids jsonb, p_rotate boolean default false)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_record record;
begin
  if not is_dispatcher() then raise exception 'Kun disponenter' using errcode = '42501'; end if;
  if coalesce(trim(p_driver ->> 'name'), '') = '' then raise exception 'Navn mangler'; end if;
  if p_id is null then
    insert into drivers(name, phone, lang, hauler_name, hauler_email, active)
    values (trim(p_driver ->> 'name'), p_driver ->> 'phone', p_driver ->> 'lang',
      p_driver ->> 'hauler_name', p_driver ->> 'hauler_email', (p_driver ->> 'active')::boolean)
    returning id into v_id;
  else
    update drivers set name = trim(p_driver ->> 'name'), phone = p_driver ->> 'phone',
       lang = p_driver ->> 'lang', hauler_name = p_driver ->> 'hauler_name',
       hauler_email = p_driver ->> 'hauler_email', active = (p_driver ->> 'active')::boolean,
       token = case when p_rotate then replace(gen_random_uuid()::text, '-', '') else token end
    where id = p_id returning id into v_id;
    if not found then raise exception 'Chaufføren findes ikke'; end if;
  end if;
  delete from driver_ids where driver_id = v_id and source = 'manual';
  for v_record in select distinct on (norm_id(id)) norm_id(id) as id, kind
      from jsonb_to_recordset(p_ids) as x(id text, kind text)
      where norm_id(id) <> '' order by norm_id(id), case kind when 'truck' then 0 when 'trailer' then 1 else 2 end
  loop
    insert into driver_ids(driver_id, id_norm, kind, source)
    values (v_id, v_record.id, v_record.kind, 'manual')
    on conflict (driver_id, id_norm) do update set kind = excluded.kind, source = 'manual';
  end loop;
  return v_id;
end $$;

create or replace function can_upload_cmr(p_token text, p_shipment text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from drivers d join trips tr on tr.driver_id = d.id join shipments sh on sh.trip_id = tr.id
    where d.token = p_token and d.active and sh.id = case when p_shipment ~
      '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then p_shipment::uuid end and sh.status = 'missing'
  )
$$;

revoke all on function preview_assignment(text, uuid), save_driver(uuid, jsonb, jsonb, boolean),
  can_upload_cmr(text, text) from public, anon, authenticated;
grant execute on function preview_assignment(text, uuid), can_upload_cmr(text, text) to anon, authenticated;
grant execute on function save_driver(uuid, jsonb, jsonb, boolean) to authenticated;
