-- =============================================================
-- Gymora Coach · Réservations en temps réel
-- Les écrans des coachs et des adhérents se mettent à jour dès qu'une séance,
-- une demande de réservation ou une inscription à un cours change.
-- Supabase Realtime respecte les règles d'accès (RLS) : chacun ne reçoit que ses lignes.
-- À exécuter après les autres fichiers. Idempotent.
-- =============================================================
do $$
declare t text;
begin
  foreach t in array array['sessions', 'booking_requests', 'class_bookings', 'group_classes', 'notifications'] loop
    if exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relname = t)
       and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- Vérification :
-- select tablename from pg_publication_tables where pubname = 'supabase_realtime' order by 1;
