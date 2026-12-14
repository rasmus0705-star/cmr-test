-- Testdata til e2e. Kører efter schema.sql + storage.sql. Kun fiktive data.
grant all on all tables in schema public to anon, authenticated, service_role;
insert into dispatchers values ('dispo@test.dk', 'Mette Lund');
insert into drivers (id, name, phone, lang, hauler_name, hauler_email, token) values
 ('00000000-0000-0000-0000-00000000000a', 'Marek Nowak', '+48 600 100 200', 'pl', 'Holm Transport', 'holm@test.dk', 'tokenmarek'),
 ('00000000-0000-0000-0000-00000000000b', 'Andrius Kazlauskas', null, 'lt', 'Vest Trans', 'vest@test.dk', 'tokenandrius'),
 ('00000000-0000-0000-0000-00000000000c', 'Ion Popescu', '+40 700 000 111', 'ro', 'Holm Transport', 'holm@test.dk', 'tokenion');
insert into driver_ids values ('00000000-0000-0000-0000-00000000000a', 'BC11AAA', 'truck', 'manual', null),
                              ('00000000-0000-0000-0000-00000000000a', 'BC22AAA', 'trailer', 'manual', null),
                              ('00000000-0000-0000-0000-00000000000c', 'RO12ABC', 'truck', 'manual', null);
set role service_role;
select ingest_trip(:'trip2'::jsonb, 'dispo@test.dk', 'holm@test.dk', 'Driver Instruction Trip 26I99990003', 'Load: …');
select ingest_trip(:'trip1'::jsonb, 'dispo@test.dk', 'vest@test.dk', 'Driver Instruction Trip 26I99990001', 'body');
select ingest_trip(:'trip3'::jsonb, 'dispo@test.dk', null, 'Driver Instruction Trip 26I99990009', 'body');
select queue_who_drives(id, 'http://127.0.0.1:8080/') from trips where driver_id is null;
reset role;
update stops set delivery_date = current_date - 2 where seq = 1;
update stops set delivery_date = current_date where seq = 2;
