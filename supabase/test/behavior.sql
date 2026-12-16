-- Adfærdstest af databasen (migreringer v1.1 + v1.2). Kører mod en lokal Postgres med stubs.sql (roller + auth.jwt()).
-- psql -v ON_ERROR_STOP=1 -v trip1="$(cat trip1.json)" ... -f behavior.sql
\set QUIET on
grant all on all tables in schema public to anon, authenticated, service_role;   -- som Supabase gør som standard
create or replace function pg_temp.ok(c boolean, m text) returns void language plpgsql as $$
begin if not coalesce(c,false) then raise exception 'FEJL: %', m; end if; raise notice 'ok  %', m; end $$;

truncate orgs, dispatcher_prefs, usage_events, dispatchers, drivers, trips, mail_outbox cascade;
insert into orgs (id, slug, name) values ('00000000-0000-0000-0000-000000000001', 'test', 'Test Speditør');
insert into dispatchers (org_id, email, name, role) values ('00000000-0000-0000-0000-000000000001', 'dispo@test.dk', 'Test Dispo', 'admin');
insert into drivers (id, org_id, name, lang, hauler_name, hauler_email) values
 ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-000000000001', 'Chauffør A', 'pl', 'Vognmand 1', 'haul1@test.dk'),
 ('00000000-0000-0000-0000-00000000000b', '00000000-0000-0000-0000-000000000001', 'Chauffør B', 'lt', 'Vognmand 2', 'haul2@test.dk'),
 ('00000000-0000-0000-0000-00000000000c', '00000000-0000-0000-0000-000000000001', 'Chauffør C', 'ro', 'Vognmand 2', 'haul2@test.dk');
insert into driver_ids values ('00000000-0000-0000-0000-00000000000a', 'BC11AAA', 'truck', 'manual', null);
select token as tok_a from drivers where name = 'Chauffør A' \gset
select token as tok_b from drivers where name = 'Chauffør B' \gset
select token as tok_c from drivers where name = 'Chauffør C' \gset

-- 1. Workeren indlæser rutemails
begin; set local role service_role;
select ingest_trip(:'trip2'::jsonb, 'dispo@test.dk', 'haul1@test.dk', 'Driver Instruction Trip 26I99990003', 'body') as r2 \gset
select ingest_trip(:'trip1'::jsonb, 'dispo@test.dk', 'haul2@test.dk', 'Driver Instruction Trip 26I99990001', 'body') as r1 \gset
commit;
select pg_temp.ok((:'r2'::jsonb ->> 'assign_status') = 'auto' and (:'r2'::jsonb ->> 'shipments')::int = 6, 'tur 2 auto-tildelt A, 6 sendinger');
select pg_temp.ok((:'r1'::jsonb ->> 'assign_status') = 'unassigned', 'tur 1 ukendt reg.nr. → uden chauffør');
select pg_temp.ok((select count(*) from trip_log where action = 'created') = 2, 'log: 2 × created');


-- 1b. "Hvem kører?"-mail og data til afsendelse
begin; set local role service_role;
select queue_who_drives((:'r1'::jsonb ->> 'trip_id')::uuid, 'https://test.github.io/cmr/') as asked1 \gset
select queue_who_drives((:'r1'::jsonb ->> 'trip_id')::uuid, 'https://test.github.io/cmr/') as asked2 \gset
select queue_who_drives((:'r2'::jsonb ->> 'trip_id')::uuid, 'https://test.github.io/cmr/') as asked3 \gset
commit;
select pg_temp.ok(:'asked1'::boolean and not :'asked2'::boolean and not :'asked3'::boolean, '"Hvem kører?" sendes én gang og kun for tur uden chauffør');
select pg_temp.ok((select body like '%assign.html?l=%&d=00000000-0000-0000-0000-00000000000b%' and to_emails = array['dispo@test.dk']
                     from mail_outbox where kind = 'who_drives'), '"Hvem kører?" har et link pr. chauffør');

-- 2. Chaufførens data
begin; set local role anon;
select get_driver_data(:'tok_a') as da \gset
commit;
select pg_temp.ok(jsonb_array_length(:'da'::jsonb -> 'trips') = 1
  and jsonb_array_length(:'da'::jsonb #> '{trips,0,shipments}') = 6, 'A ser 1 tur med 6 sendinger');
select pg_temp.ok((:'da'::jsonb #> '{trips,0,recipients}') = '["dispo@test.dk"]', 'standard-modtager = dispo');

-- 3. "Hvem kører?"-link
select link_token as lt1, id as trip1_id from trips where trip_no = '26I99990001' \gset
select id as trip2_id from trips where trip_no = '26I99990003' \gset
begin; set local role anon;
select assign_link_info(:'lt1') as info \gset
select assign_by_link(:'lt1', '00000000-0000-0000-0000-00000000000b');
commit;
select pg_temp.ok(jsonb_array_length(:'info'::jsonb -> 'drivers') = 3 and (:'info'::jsonb ->> 'tripNo') = '26I99990001', 'assign_link_info viser tur og 3 chauffører');
select pg_temp.ok(exists (select 1 from driver_ids where id_norm = 'E1111AA' and source = 'learned' and driver_id = '00000000-0000-0000-0000-00000000000b'), 'B har lært E1111AA');
select pg_temp.ok((select not locked and assign_status = 'manual' from trips where id = :'trip1_id'), 'link-valg låser ikke turen');
begin; set local role service_role;
select ingest_trip(:'trip1'::jsonb, 'dispo@test.dk', null, 's', 'b') as r1b \gset
commit;
select pg_temp.ok((:'r1b'::jsonb ->> 'assign_status') = 'auto' and (:'r1b'::jsonb ->> 'driver_id') = '00000000-0000-0000-0000-00000000000b', 'ny mail på tur 1 → auto til B via lært reg.nr.');

-- 4. Dispo flytter 2 sendinger fra A til B (nedbrud)
select array_agg(id order by ship_key) filter (where ship_key like 'REF:TRO%') as tro from shipments where trip_id = :'trip2_id' \gset
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select move_shipments((:'tro'::uuid[])[1:2], '00000000-0000-0000-0000-00000000000b', 'Trækker defekt') as moved \gset
commit;
select pg_temp.ok(:moved = 2, '2 sendinger flyttet');
select pg_temp.ok((select locked from trips where id = :'trip2_id'), 'tur 2 låst efter flyt');
select pg_temp.ok((select to_emails @> array['haul1@test.dk','haul2@test.dk'] from mail_outbox where kind = 'reassigned' order by id desc limit 1), 'besked til begge vognmænd i mail-køen');
begin; set local role anon;
select get_driver_data(:'tok_a') as da2 \gset
select get_driver_data(:'tok_b') as db2 \gset
commit;
select pg_temp.ok(jsonb_array_length(:'da2'::jsonb #> '{trips,0,shipments}') = 4, 'A ser nu 4 sendinger');
select pg_temp.ok((select count(*) from jsonb_array_elements(:'db2'::jsonb -> 'trips')) = 2
  and (select jsonb_array_length(t -> 'shipments') from jsonb_array_elements(:'db2'::jsonb -> 'trips') t where t ->> 'tripNo' = '26I99990003') = 2,
  'B ser tur 1 + 2 sendinger på tur 2');

-- 5. Indsendelse: A må stadig sende for flyttet sending (7 dage), C må ikke
begin; set local role anon;
select submit_cmr(:'tok_a', (:'tro'::uuid[])[1], 'cmr', array[:'tok_a' || '/x/1.pdf'], array['dispo@test.dk','Foo@Bar.dk','ugyldig']) as cmr1 \gset
commit;
select pg_temp.ok((select recipients = array['dispo@test.dk','foo@bar.dk'] from cmr_docs where id = :'cmr1'), 'A sender for flyttet sending; ugyldig modtager filtreret');
begin; set local role anon;
select submit_cmr(:'tok_a', (:'tro'::uuid[])[2], 'cmr', array[:'tok_a' || '/x/2.pdf'], array['dispo@test.dk'], null, null, null, '11111111-1111-1111-1111-111111111111') as cid1 \gset
select submit_cmr(:'tok_a', (:'tro'::uuid[])[2], 'cmr', array[:'tok_a' || '/x/2.pdf'], array['dispo@test.dk'], null, null, null, '11111111-1111-1111-1111-111111111111') as cid2 \gset
commit;
select pg_temp.ok(:'cid1' = :'cid2' and (select count(*) from cmr_docs where client_id = '11111111-1111-1111-1111-111111111111') = 1, 'samme client_id to gange giver én CMR');
delete from cmr_docs where id = :'cid1'; update shipments set status = 'missing' where id = (:'tro'::uuid[])[2];
select set_config('t.tok_a', :'tok_a', false), set_config('t.tok_b', :'tok_b', false), set_config('t.tok_c', :'tok_c', false),
       set_config('t.ship1', (select id::text from shipments where ship_key = 'REF:4000011'), false);
do $$ begin
  set local role anon;
  perform submit_cmr(current_setting('t.tok_c'), current_setting('t.ship1')::uuid, 'cmr',
                     array[current_setting('t.tok_c') || '/x/1.pdf'], array['dispo@test.dk']);
  raise exception 'C burde være afvist';
exception when others then
  if sqlerrm like 'C burde%' then raise; end if;
  if sqlerrm <> 'Sendingen hører ikke til chaufføren' then raise exception 'forkert fejl: %', sqlerrm; end if;
  raise notice 'ok  C afvist: %', sqlerrm;
end $$;
do $$ begin
  set local role anon;
  perform submit_cmr(current_setting('t.tok_a'), current_setting('t.ship1')::uuid, 'cmr',
                     array[current_setting('t.tok_b') || '/x/1.pdf'], array['dispo@test.dk']);
  raise exception 'forkert sti burde være afvist';
exception when others then
  if sqlerrm like '%burde%' then raise; end if;
  if sqlerrm <> 'Ugyldig filsti' then raise exception 'forkert fejl: %', sqlerrm; end if;
  raise notice 'ok  forkert filsti afvist: %', sqlerrm;
end $$;

-- 6. Låst tur: ny rutemail med andet reg.nr. ændrer intet, dispo får besked
begin; set local role service_role;
select ingest_trip(jsonb_set(jsonb_set(:'trip2'::jsonb, '{vehicles,truck}', '"ZZ999"'), '{vehicles,ids}', '["ZZ999","BC22AAA"]'), 'dispo@test.dk', null, 's', 'b') as rl \gset
commit;
select pg_temp.ok((:'rl'::jsonb ->> 'locked')::boolean and (select truck from trips where id = :'trip2_id') = 'BC11AAA', 'låst tur uændret');
select pg_temp.ok(exists (select 1 from mail_outbox where kind = 'locked_changed' and to_emails = array['dispo@test.dk']), 'dispo får "låst – nyt reg.nr."-mail');

-- 7. Dispo-rettelser
select id as stop1 from stops where trip_id = :'trip2_id' and seq = 1 \gset
select id as ship_close from shipments where ship_key = 'REF:4000011' \gset
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select set_stop_date(:'stop1', '2026-12-20');
select set_shipment_status(:'ship_close', 'closed', 'Modtaget pr. mail');
select set_trip_recipients(:'trip2_id', array['Dispo@Test.dk', 'kunde@firma.dk', 'nej']);
commit;
select pg_temp.ok((select delivery_date = '2026-12-20' and not date_estimated from stops where id = :'stop1'), 'stopdato rettet');
select pg_temp.ok((select status from shipments where id = :'ship_close') = 'closed', 'sending lukket uden CMR');
select pg_temp.ok((select cmr_recipients = array['dispo@test.dk','kunde@firma.dk'] from trips where id = :'trip2_id'), 'modtagere sat og renset');
select pg_temp.ok((select count(*) from missing_cmr where trip_id = :'trip2_id') = 5, 'missing_cmr: 5 åbne på tur 2 (1 i kø + 4 mangler)');


begin; set local role service_role;
select pending_cmr(5) as pend \gset
commit;
select pg_temp.ok(jsonb_array_length(:'pend'::jsonb) = 1 and (:'pend'::jsonb #>> '{0,trip,no}') = '26I99990003'
  and (:'pend'::jsonb #>> '{0,driver,name}') = 'Chauffør A' and (:'pend'::jsonb #>> '{0,shipment,loading_ref}') like 'TRO-%', 'pending_cmr giver alt til mailen');
update stops set delivery_date = current_date - 2 where trip_id = :'trip2_id';
update stops set delivery_date = current_date + 1 where trip_id = :'trip1_id';   -- testen må ikke afhænge af dagens dato
begin; set local role service_role;
select queue_digest('https://test.github.io/cmr/') as dg1 \gset
select queue_digest('https://test.github.io/cmr/') as dg2 \gset
commit;
select pg_temp.ok(:dg1 = 1 and :dg2 = 0, 'daglig oversigt: 1 mail, ikke dobbelt samme dag');
select pg_temp.ok((select subject from mail_outbox where kind = 'digest') = 'CMR mangler: 5 sendinger', 'oversigt tæller 5 sendinger');

-- 8. Afsendelse, gensend, oprydning
begin; set local role service_role;
select mark_cmr_sent(:'cmr1', true);
commit;
select pg_temp.ok((select status from shipments where id = (:'tro'::uuid[])[1]) = 'sent', 'sending markeret sendt');
do $$ begin
  set local role authenticated; perform set_config('request.jwt.claims', '{"email":"dispo@test.dk"}', true);
  perform set_shipment_status((select shipment_id from cmr_docs limit 1), 'closed');
  raise exception 'burde fejle';
exception when others then if sqlerrm = 'burde fejle' then raise; end if; raise notice 'ok  sendt sending kan ikke lukkes: %', sqlerrm;
end $$;
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select resend_cmr(:'cmr1', array['ny@modtager.dk']) as cmr2 \gset
select new_driver_token('00000000-0000-0000-0000-00000000000c') as newtok \gset
commit;
select pg_temp.ok((select status = 'pending' and recipients = array['ny@modtager.dk'] from cmr_docs where id = :'cmr2'), 'gensend laver ny afsendelse');
select pg_temp.ok(length(:'newtok') = 36 and (select token from drivers where name = 'Chauffør C') = :'newtok', 'nyt chauffør-link');
update cmr_docs set sent_at = now() - interval '40 days' where id = :'cmr1';
begin; set local role service_role;
select count(*) as purge_n from files_to_purge(30) \gset
commit;
select pg_temp.ok(:purge_n = 0, 'filer slettes ikke mens en gensendelse venter');
begin; set local role service_role; select mark_cmr_sent(:'cmr2', true); commit;
update cmr_docs set sent_at = now() - interval '40 days';
begin; set local role service_role;
select count(*) as purge_n2 from files_to_purge(30) \gset
select mark_files_purged(array(select cmr_id from files_to_purge(30)));
commit;
select pg_temp.ok(:purge_n2 = 2 and (select count(*) from cmr_docs where files_purged_at is not null) = 2, 'filer over 30 dage markeret slettet');


-- 8b. Fejl ved afsendelse: venter 5 min. mellem forsøg, giver dispo besked efter 3. forsøg
select id as ship_fail from shipments where ship_key = 'PU:AFSENDER1>DK9550MARIAGER' \gset
begin; set local role anon;
select submit_cmr(:'tok_a', :'ship_fail', 'cmr', array[:'tok_a' || '/f/1.pdf'], array['dispo@test.dk']) as cmrf \gset
commit;
begin; set local role service_role;
select mark_cmr_sent(:'cmrf', false, 'Brevo 500');
select jsonb_array_length(pending_cmr(10)) as pend_after1 \gset
commit;
select pg_temp.ok(:pend_after1 = 0, 'efter fejl venter afsendelsen 5 min.');
update cmr_docs set last_attempt_at = now() - interval '11 minutes' where id = :'cmrf';
begin; set local role service_role;
select mark_cmr_sent(:'cmrf', false, 'Brevo 500');
update cmr_docs set last_attempt_at = now() - interval '11 minutes' where id = :'cmrf';
select mark_cmr_sent(:'cmrf', false, 'Brevo 500');
commit;
select pg_temp.ok((select status = 'error' and attempts = 3 from cmr_docs where id = :'cmrf')
  and exists (select 1 from mail_outbox where kind = 'cmr_failed' and to_emails = array['dispo@test.dk']), 'efter 3 fejl: status error + besked til dispo');

-- 9. Udenforstående
begin; set local role authenticated; set local request.jwt.claims = '{"email":"fremmed@x.dk"}';
select count(*) as seen from trips \gset
select count(*) as seen_mail from mail_outbox \gset
commit;
select pg_temp.ok(:seen = 0 and :seen_mail = 0, 'fremmed bruger ser 0 ture og 0 mails');
begin; set local role anon;
select count(*) as anon_seen from trips \gset
commit;
select pg_temp.ok(:anon_seen = 0, 'anon ser 0 ture');
do $$ begin
  set local role authenticated; perform set_config('request.jwt.claims', '{"email":"fremmed@x.dk"}', true);
  perform assign_driver((select id from trips limit 1), null);
  raise exception 'burde fejle';
exception when others then if sqlerrm = 'burde fejle' then raise; end if; raise notice 'ok  fremmed kan ikke tildele: %', sqlerrm;
end $$;

-- 10. Dispo tildeler hele turen manuelt + lås op → ny mail matcher igen
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select assign_driver(:'trip1_id', '00000000-0000-0000-0000-00000000000c', 'Syg chauffør');
commit;
select pg_temp.ok((select driver_id = '00000000-0000-0000-0000-00000000000c' and locked and prev_driver_id = '00000000-0000-0000-0000-00000000000b' from trips where id = :'trip1_id'), 'manuel tildeling låser og husker forrige chauffør');
select pg_temp.ok(not exists (select 1 from driver_ids where driver_id = '00000000-0000-0000-0000-00000000000c'), 'manuelt skift lærer ikke reg.nr. (C kører i anden bil)');
begin; set local role anon;
select get_driver_data(:'tok_b') as db3 \gset
commit;
select pg_temp.ok((select count(*) from jsonb_array_elements(:'db3'::jsonb -> 'trips') t where t ->> 'tripNo' = '26I99990001') = 0, 'B ser ikke længere tur 1');
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select set_trip_lock(:'trip1_id', false);
commit;
begin; set local role service_role;
select ingest_trip(:'trip1'::jsonb, null, null, 's', 'b') as r1c \gset
commit;
select pg_temp.ok((:'r1c'::jsonb ->> 'driver_id') = '00000000-0000-0000-0000-00000000000b', 'oplåst tur matcher reg.nr. igen');

-- 11. Annulleret sending + slet gamle data
select pg_temp.ok((select count(*) from trip_log) >= 12, 'log har ' || (select count(*) from trip_log) || ' linjer');
update shipments set status = 'sent' where trip_id = :'trip1_id';
update trips set updated_at = now() - interval '100 days', received_at = now() - interval '100 days' where id = :'trip1_id';
update drivers set active = false, deactivated_at = now() - interval '100 days' where name = 'Chauffør C';
begin; set local role service_role;
select purge_old_data() as pr \gset
commit;
select pg_temp.ok((:'pr'::jsonb ->> 'trips_deleted')::int = 1 and (:'pr'::jsonb ->> 'drivers_deleted')::int = 1, 'oprydning: ' || :'pr');
select pg_temp.ok(not exists (select 1 from trips where id = :'trip1_id') and exists (select 1 from trips where id = :'trip2_id'), 'kun den afsluttede gamle tur er slettet');

-- 12. Læse-RPC'er til dispo-siden
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select dispo_me() as me \gset
select dispo_overview() as ov \gset
select dispo_trips(null, 'all') as tl \gset
select dispo_trips('tro-000002', 'all') as tl2 \gset
select dispo_trip(:'trip2_id') as td \gset
select save_driver('{"name":" Ny Chauffør ","lang":"bg","haulerEmail":"HAUL3@test.dk"}') as nd \gset
select add_driver_id(:'nd', 'ab 12-345') as nid \gset
select dispo_drivers() as dl \gset
commit;
select pg_temp.ok((:'me'::jsonb ->> 'isDispatcher')::boolean, 'dispo_me kender disponenten');
select pg_temp.ok(jsonb_typeof(:'ov'::jsonb -> 'missing') = 'array' and jsonb_typeof(:'ov'::jsonb -> 'errors') = 'array', 'dispo_overview');
select pg_temp.ok(jsonb_array_length(:'tl'::jsonb) = 1 and jsonb_array_length(:'tl2'::jsonb) = 1, 'dispo_trips med søgning på loading ref');
select pg_temp.ok(jsonb_array_length(:'td'::jsonb -> 'shipments') = 6 and jsonb_array_length(:'td'::jsonb -> 'log') > 3
  and (:'td'::jsonb ->> 'locked')::boolean, 'dispo_trip har sendinger, dokumenter og log');
select pg_temp.ok(:'nid' = 'AB12345' and (select hauler_email from drivers where id = :'nd') = 'haul3@test.dk', 'save_driver + add_driver_id normaliserer');
select pg_temp.ok(jsonb_array_length(:'dl'::jsonb) = 3, 'dispo_drivers');
do $$ begin
  set local role authenticated; perform set_config('request.jwt.claims', '{"email":"fremmed@x.dk"}', true);
  perform dispo_trips();
  raise exception 'burde fejle';
exception when others then if sqlerrm = 'burde fejle' then raise; end if; raise notice 'ok  fremmed kan ikke læse ture: %', sqlerrm;
end $$;

-- 13. Flere firmaer: adskillelse, indstillinger, forbrug, alarmer
\set orgA '00000000-0000-0000-0000-000000000001'
\set orgB '00000000-0000-0000-0000-000000000002'
insert into orgs (id, slug, name, inbound_address, allowed_senders) values (:'orgB', 'firma-b', 'Firma B', 'cmr-b@test.dk', '{@b.dk}');
insert into dispatchers (org_id, email, name, role) values (:'orgB', 'dispo@b.dk', 'B Dispo', 'admin');
insert into drivers (id, org_id, name, lang) values ('00000000-0000-0000-0000-0000000000b1', :'orgB', 'Chauffør B1', 'pl');
insert into driver_ids values ('00000000-0000-0000-0000-0000000000b1', 'BC11AAA', 'truck', 'manual', null);   -- samme reg.nr. som A i firma A
do $$ begin
  set local role service_role; perform ingest_trip('{"tripNo":"X1","vehicles":{"ids":[]}}'::jsonb);
  raise exception 'burde fejle';
exception when others then if sqlerrm = 'burde fejle' then raise; end if; raise notice 'ok  rutemail uden firma afvises, når der er flere firmaer: %', sqlerrm;
end $$;
begin; set local role service_role;
select org_for_inbound('CMR-B@test.dk') ->> 'slug' as inb \gset
select org_for_inbound('ukendt@x.dk') is null as inb_unknown \gset
select ingest_trip(:'trip2'::jsonb, 'dispo@b.dk', null, 's', 'b', :'orgB') as rb \gset
commit;
select pg_temp.ok(:'inb' = 'firma-b' and :'inb_unknown'::boolean, 'firma findes ud fra modtageradressen');
select pg_temp.ok((:'rb'::jsonb ->> 'created')::boolean and (:'rb'::jsonb ->> 'trip_id') <> :'trip2_id'
  and (:'rb'::jsonb ->> 'driver_id') = '00000000-0000-0000-0000-0000000000b1', 'samme turnr. i firma B er en ny tur og matcher kun B''s chauffør');
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@b.dk"}';
select jsonb_array_length(dispo_trips(null, 'all')) as b_trips \gset
select count(*) as b_rows from trips \gset
select count(*) as b_drv from drivers \gset
select can_read_cmr_file((select files[1] from cmr_docs limit 1)) as b_file \gset
commit;
select pg_temp.ok(:b_trips = 1 and :b_rows = 1 and :b_drv = 1 and not :'b_file'::boolean, 'firma B ser kun egne ture, chauffører og filer');
select set_config('t.trip2', :'trip2_id', false), set_config('t.shipA', (select id::text from shipments where trip_id = :'trip2_id' limit 1), false);
do $$
declare f text; ok int := 0;
begin
  set local role authenticated; perform set_config('request.jwt.claims', '{"email":"dispo@b.dk"}', true);
  foreach f in array array['dispo_trip','assign_driver','set_trip_lock','move','status','driver'] loop
    begin
      case f
        when 'dispo_trip'    then perform dispo_trip(current_setting('t.trip2')::uuid);
        when 'assign_driver' then perform assign_driver(current_setting('t.trip2')::uuid, '00000000-0000-0000-0000-0000000000b1');
        when 'set_trip_lock' then perform set_trip_lock(current_setting('t.trip2')::uuid, false);
        when 'move'          then perform move_shipments(array[current_setting('t.shipA')::uuid], '00000000-0000-0000-0000-0000000000b1');
        when 'status'        then perform set_shipment_status(current_setting('t.shipA')::uuid, 'cancelled');
        when 'driver'        then perform set_driver_active('00000000-0000-0000-0000-00000000000a', false);
      end case;
      raise exception 'IKKE AFVIST: %', f;
    exception when others then
      if sqlerrm like 'IKKE AFVIST%' then raise; end if; ok := ok + 1;
    end;
  end loop;
  raise notice 'ok  firma B kan ikke læse eller rette firma A''s data (% forsøg afvist)', ok;
end $$;
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select can_read_cmr_file((select files[1] from cmr_docs limit 1)) as a_file \gset
commit;
select pg_temp.ok(:'a_file'::boolean, 'firma A kan åbne egne filer');

-- Roller og indstillinger
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select save_member('Medarb@Test.dk', 'Medarbejder', 'dispatcher');
select save_settings('{"ccRecipients":["Arkiv@Test.dk"],"fileDays":14,"allowedSenders":["@test.dk"," dispo@test.dk "],"mailFromName":"Test Speditør CMR"}');
select jsonb_array_length(dispo_members()) as members \gset
commit;
select pg_temp.ok(:members = 2 and (select cc_recipients = '{arkiv@test.dk}' and file_days = 14 and allowed_senders = '{@test.dk,dispo@test.dk}' from orgs where id = :'orgA'),
  'admin gemmer indstillinger og brugere (mails renset)');
do $$ begin
  set local role authenticated; perform set_config('request.jwt.claims', '{"email":"medarb@test.dk"}', true);
  perform dispo_settings();
  perform save_settings('{"fileDays":1}');
  raise exception 'burde fejle';
exception when others then if sqlerrm = 'burde fejle' then raise; end if; raise notice 'ok  disponent uden admin-rolle kan læse, men ikke ændre indstillinger: %', sqlerrm;
end $$;
do $$ begin
  set local role authenticated; perform set_config('request.jwt.claims', '{"email":"dispo@test.dk"}', true);
  perform save_settings('{"ccRecipients":["ikke-en-mail"]}');
  raise exception 'burde fejle';
exception when others then if sqlerrm = 'burde fejle' then raise; end if; raise notice 'ok  ugyldig mail afvises: %', sqlerrm;
end $$;
begin; set local role anon;
select submit_cmr(:'tok_a', (:'tro'::uuid[])[2], 'cmr', array[:'tok_a' || '/cc/1.pdf'], array['dispo@test.dk']) as cmrcc \gset
commit;
select pg_temp.ok((select recipients @> '{arkiv@test.dk,dispo@test.dk}' from cmr_docs where id = :'cmrcc')
  and not exists (select 1 from driver_contacts where email = 'arkiv@test.dk'), 'firmaets kopi-modtager tilføjes automatisk');

-- Disponent i to firmaer
insert into dispatchers (org_id, email, name, role) values (:'orgB', 'dispo@test.dk', 'Test Dispo', 'dispatcher');
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select dispo_select_org(:'orgA');
select my_org() as cur1 \gset
select jsonb_array_length(dispo_me() -> 'orgs') as n_orgs \gset
select dispo_select_org(:'orgB');
select my_org() as cur2 \gset
select is_org_admin() as admin_b \gset
select dispo_select_org(:'orgA');
commit;
select pg_temp.ok(:'cur1' = :'orgA' and :'cur2' = :'orgB' and :n_orgs = 2 and not :'admin_b'::boolean, 'skift mellem firmaer med rolle pr. firma');

-- Forbrug
begin; set local role authenticated; set local request.jwt.claims = '{"email":"dispo@test.dk"}';
select dispo_usage(12) as us \gset
commit;
select pg_temp.ok((:'us'::jsonb -> 0 ->> 'shipments_done')::int = 1 and (:'us'::jsonb -> 0 ->> 'cmr_mails')::int = 2
  and (:'us'::jsonb -> 0 ->> 'shipments_closed')::int = 1 and (:'us'::jsonb -> 0 ->> 'trips')::int >= 2,
  'forbrug: 1 sending afsluttet trods gensendelse, 2 CMR-mails, 1 lukket uden CMR');
update orgs set unit_price = 2.50, free_units = 0 where id = :'orgA';
select pg_temp.ok((select amount = 2.50 from usage_monthly where org_id = :'orgA'), 'beløb = sendinger × pris');
do $$ begin
  set local role authenticated; perform set_config('request.jwt.claims', '{"email":"medarb@test.dk"}', true);
  perform dispo_usage();
  raise exception 'burde fejle';
exception when others then if sqlerrm = 'burde fejle' then raise; end if; raise notice 'ok  kun admin ser forbrug';
end $$;

-- Alarmer
update orgs set last_mail_at = '2026-12-11 15:00+01' where id = :'orgA';                            -- fredag
update orgs set last_mail_at = now() where id = :'orgB';
begin; set local role service_role;
-- mandag: weekenden tæller ikke med
select queue_alerts('platform@test.dk', 'Europe/Copenhagen', '2026-12-14 10:00+01') as al_mon \gset
commit;
select pg_temp.ok(not exists (select 1 from mail_outbox where kind = 'alert_no_mail'), 'mandag morgen: ingen falsk alarm efter weekenden');
begin; set local role service_role;
select queue_alerts('platform@test.dk', 'Europe/Copenhagen', '2026-12-16 10:00+01') as al_wed \gset
select queue_alerts('platform@test.dk', 'Europe/Copenhagen', '2026-12-16 11:00+01') as al_wed2 \gset
select queue_alerts('platform@test.dk', 'Europe/Copenhagen', '2026-12-19 11:00+01') as al_sat \gset
select health() ->> 'db' as hdb \gset
commit;
select pg_temp.ok((select to_emails @> '{dispo@test.dk,platform@test.dk}' and not to_emails @> '{medarb@test.dk}' from mail_outbox where kind = 'alert_no_mail' and org_id = :'orgA')
  and not exists (select 1 from mail_outbox where kind = 'alert_no_mail' and org_id = :'orgB') and :al_wed2 = 0 and :al_sat = 0,
  'alarm ved stilhed: til admins + platform, kun én gang pr. dag, ikke i weekenden');
select pg_temp.ok(exists (select 1 from mail_outbox where kind = 'alert_send' and org_id = :'orgA'), 'alarm ved fejlede afsendelser');
select pg_temp.ok(:'hdb' = 'ok', 'health() svarer');
\echo ALLE TEST OK
