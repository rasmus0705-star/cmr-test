-- =====================================================================
-- CMR-app · test v1 · billedlager
-- Kør efter schema.sql (SQL Editor → Run).
-- Filer gemmes som  cmr/<chauffør-token>/<sending-id>/<uuid>.pdf|jpg
-- =====================================================================

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('cmr', 'cmr', false, 10485760, array['application/pdf','image/jpeg'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- Chaufføren må uploade til sin egen mappe (første mappe = gyldigt token). Ingen læse- eller sletteadgang.
drop policy if exists "cmr: chauffør upload" on storage.objects;
create policy "cmr: chauffør upload" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'cmr' and name ~ '^[0-9a-f]+/[0-9a-f-]{36}/[0-9a-f-]{36}[.](pdf|jpg)$'
    and public.can_upload_cmr((storage.foldername(name))[1], (storage.foldername(name))[2]));

-- Disponenter må se filerne (dispo-siden laver signerede links).
drop policy if exists "cmr: dispo læser" on storage.objects;
create policy "cmr: dispo læser" on storage.objects
  for select to authenticated
  using (bucket_id = 'cmr' and public.is_dispatcher());

-- Apps Script bruger service-nøglen og har derfor fuld adgang uden policy.
