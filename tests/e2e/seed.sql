-- Testdata til e2e. Kører efter schema.sql + storage.sql. Kun fiktive data.
grant all on all tables in schema public to anon, authenticated, service_role;
update orgs set slug = 'holm', name = 'Holm Spedition', inbound_address = 'cmr-test@beersniffer.dk',
                cc_recipients = '{arkiv@holm.dk}' where slug = 'standard';
insert into orgs (id, slug, name, inbound_address) values ('00000000-0000-0000-0000-0000000000f2', 'nord', 'Nord Spedition', 'cmr-nord@beersniffer.dk');
insert into dispatchers (org_id, email, name, role) select id, 'dispo@test.dk', 'Mette Lund', 'admin' from orgs where slug = 'holm';
insert into dispatchers (org_id, email, name, role) values ('00000000-0000-0000-0000-0000000000f2', 'dispo@test.dk', 'Mette Lund', 'dispatcher');
insert into drivers (id, org_id, name, phone, lang, hauler_name, hauler_email, token)
select x.id::uuid, o.id, x.name, x.phone, x.lang, x.hauler, x.he, x.token from orgs o, (values
 ('00000000-0000-0000-0000-00000000000a', 'Marek Nowak', '+48 600 100 200', 'pl', 'Holm Transport', 'holm@test.dk', 'tokenmarek'),
 ('00000000-0000-0000-0000-00000000000b', 'Andrius Kazlauskas', null, 'lt', 'Vest Trans', 'vest@test.dk', 'tokenandrius'),
 ('00000000-0000-0000-0000-00000000000c', 'Ion Popescu', '+40 700 000 111', 'ro', 'Holm Transport', 'holm@test.dk', 'tokenion'))
 as x(id, name, phone, lang, hauler, he, token) where o.slug = 'holm';
insert into driver_ids values ('00000000-0000-0000-0000-00000000000a', 'BC11AAA', 'truck', 'manual', null),
                              ('00000000-0000-0000-0000-00000000000a', 'BC22AAA', 'trailer', 'manual', null),
                              ('00000000-0000-0000-0000-00000000000c', 'RO12ABC', 'truck', 'manual', null);
set role service_role;
select ingest_trip(:'trip2'::jsonb, 'dispo@test.dk', 'holm@test.dk', 'Driver Instruction Trip 26I99990003', 'Load: …', (select id from orgs where slug = 'holm'));
select ingest_trip(:'trip1'::jsonb, 'dispo@test.dk', 'vest@test.dk', 'Driver Instruction Trip 26I99990001', 'body', (select id from orgs where slug = 'holm'));
select ingest_trip(:'trip3'::jsonb, 'dispo@test.dk', null, 'Driver Instruction Trip 26I99990009', 'body', (select id from orgs where slug = 'holm'));
select queue_who_drives(id, 'http://127.0.0.1:8080/') from trips where driver_id is null;
reset role;
update stops set delivery_date = current_date - 2 where seq = 1;
update stops set delivery_date = current_date where seq = 2;
