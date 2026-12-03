-- =============================================================
-- GYMORA COACH · INSTALLATION ÉTAPE 2 / 2 (après INSTALL-1.sql)
-- Supabase → SQL Editor → New query → coller TOUT ce fichier → Run.
-- =============================================================


-- ################ v5-roles.sql ################
-- =============================================================
-- Gymora Coach — V5 : rôles (head coach), fiche coach, espace admin
--
-- ORDRE D'EXÉCUTION :
--   schema.sql → v5-roles.sql (CE FICHIER) → v5-planning.sql → v5-planning-2.sql → v5-bilan.sql
--   → health-data.sql → reclamations.sql → v5-securite.sql (toujours en dernier)
-- Après toute ré-exécution de schema.sql : relancer ce fichier puis v5-securite.sql.
--
-- Idempotent : peut être relancé sans risque.
--
-- ⚠ Postgres n'autorise pas l'utilisation d'une nouvelle valeur d'enum dans la même transaction
--   que son ajout. Les fonctions ci-dessous comparent donc role::text (aucun cast vers 'head_coach'),
--   ce qui permet de tout exécuter d'un coup. Si l'éditeur SQL signale malgré tout
--   « unsafe use of new value », exécute d'abord la ligne ALTER TYPE seule, puis le reste.
-- =============================================================

-- ---------- 1. Nouveau rôle ----------
alter type user_role add value if not exists 'head_coach';

-- ---------- 2. Fiche coach ----------
alter table profiles add column if not exists phone       text;
alter table profiles add column if not exists active      boolean not null default true;
alter table profiles add column if not exists coach_pct   numeric(5,2) not null default 0;  -- ancien % coach (plus utilisé : l'application n'a plus de fonctions d'argent)
alter table profiles add column if not exists sales_pct   numeric(5,2) not null default 0;  -- ancien % commercial (plus utilisé)
alter table profiles add column if not exists specialties text[] not null default '{}';

do $$ begin
  alter table profiles add constraint profiles_coach_pct_range check (coach_pct between 0 and 100);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table profiles add constraint profiles_sales_pct_range check (sales_pct between 0 and 100);
exception when duplicate_object then null; end $$;

create index if not exists profiles_role_idx on profiles(role);
create index if not exists sessions_coach_idx on sessions(coach_id, starts_at);

-- ---------- 3. Fonctions d'aide ----------
-- Définition de démarrage, nécessaire aux scripts suivants (v5-planning, v5-bilan…).
-- La RÉFÉRENCE est supabase/v5-securite.sql, qui les redéfinit à l'identique (exécuté en dernier).
-- Un compte désactivé (active = false) perd ses droits de personnel.
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role::text = 'admin' and active from profiles where id = auth.uid()), false)
$$;

-- Admin ou head coach : voient tous les clients, affectent les séances, gèrent les dossiers de l'équipe
create or replace function public.is_manager() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role::text in ('admin', 'head_coach') and active from profiles where id = auth.uid()), false)
$$;

-- Personnel : admin, head coach ou coach
create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role::text in ('admin', 'head_coach', 'coach') and active from profiles where id = auth.uid()), false)
$$;

-- Le profil `pid` est-il un membre ACTIF de l'équipe ? (utilisé par les déclencheurs d'intégrité)
create or replace function public.is_active_staff_profile(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from profiles p
    where p.id = pid and p.role::text in ('admin', 'head_coach', 'coach') and coalesce(p.active, true)
  )
$$;

-- Le membre du personnel connecté a une séance (affectée / acceptée / réalisée…) avec ce client.
-- Les séances refusées ou annulées ne donnent pas accès au dossier.
create or replace function public.coach_has_session_with(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_staff() and exists (
    select 1 from sessions s
    where s.client_id = cid and s.coach_id = auth.uid() and s.status::text not in ('refusee', 'annulee')
  )
$$;

-- VOIR un dossier client : un manager, le coach référent, un coach qui a une séance avec ce client,
-- ou l'adhérent lui-même (compte relié).
create or replace function public.can_see_client(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_manager()
    or exists (select 1 from clients c where c.id = cid and c.user_id = auth.uid())
    or (public.is_staff() and exists (select 1 from clients c where c.id = cid and c.coach_id = auth.uid()))
    or public.coach_has_session_with(cid)
$$;

-- GÉRER un dossier client (écrire) : le coach référent (actif) ou un manager.
create or replace function public.can_manage_client(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_manager() or (
    public.is_staff() and exists (select 1 from clients c where c.id = cid and c.coach_id = auth.uid())
  )
$$;

-- ---------- 4. Protection des profils ----------
-- Déclencheur profiles_protect_role (seul un admin change rôle / activation, dernier admin actif,
-- passation avant désactivation, dossier adhérent délié) : défini dans v5-securite.sql.

-- ---------- 5. Politiques (RLS) ----------
-- profiles : lecture soi-même ou personnel ; écriture soi-même ou admin (inchangé, is_staff mis à jour)
drop policy if exists "profiles read" on profiles;
create policy "profiles read" on profiles for select
  using (id = auth.uid() or public.is_staff());
drop policy if exists "profiles update self" on profiles;
create policy "profiles update self" on profiles for update
  using (id = auth.uid() or public.is_admin())
  with check (id = auth.uid() or public.is_admin());
-- Profils créés par l'admin sans passer par le déclencheur (rare : la création passe par Supabase Auth)
drop policy if exists "profiles admin insert" on profiles;
create policy "profiles admin insert" on profiles for insert with check (public.is_admin());

-- clients, séances, exercices de séance : politiques définies dans v5-securite.sql (exécuté en dernier).
-- Ancienne politique trop large retirée ici aussi (un coach pouvait écrire toute séance où il est coach) :
drop policy if exists "sessions write" on sessions;

-- tâches : le manager voit toutes les tâches de l'équipe
do $$ begin
  if to_regclass('public.tasks') is not null then
    drop policy if exists "tasks staff" on tasks;
    create policy "tasks staff" on tasks for all
      using (public.is_manager() or (public.is_staff() and (assigned_to = auth.uid() or created_by = auth.uid())))
      with check (public.is_staff());
  end if;
end $$;

-- Les autres politiques (mesures, bilans, messages, factures, programmes, santé connectée…) passent par
-- can_see_client / can_manage_client / is_staff : elles héritent automatiquement du head coach.
-- Les données financières sensibles (tarifs, packages, paramètres) restent réservées à is_admin().

-- ---------- 6. Vérification ----------
-- select id, full_name, role, active, coach_pct, sales_pct, specialties from profiles where role <> 'client';


-- ################ v5-planning.sql ################
-- =============================================================
-- Gymora Coach · V5 · Planning de l'équipe
-- Disponibilités des coachs, congés, cycle des séances
-- (affectation → acceptation / refus / report → démarrée → terminée).
--
-- ORDRE D'EXÉCUTION :
--   schema.sql → v5-roles.sql → v5-planning.sql (CE FICHIER) → v5-planning-2.sql → v5-bilan.sql
--   → health-data.sql → reclamations.sql → v5-securite.sql (toujours en dernier)
-- Dépend des fonctions is_staff() / is_manager() de v5-roles.sql (référence : v5-securite.sql).
--
-- Script idempotent : peut être relancé sans risque.
--
-- ⚠ ALTER TYPE ... ADD VALUE : si votre éditeur SQL exécute tout dans une
--   seule transaction et signale « unsafe use of new value », exécutez d'abord
--   la section 1 seule, puis le reste du script.
-- =============================================================

-- ---------- 1. Nouveaux statuts de séance et rôle head coach ----------
alter type session_status add value if not exists 'acceptee';
alter type session_status add value if not exists 'refusee';
alter type session_status add value if not exists 'reportee';
alter type session_status add value if not exists 'en_cours';
alter type user_role add value if not exists 'head_coach';

-- ---------- 2. Nouvelles colonnes des séances ----------
alter table sessions add column if not exists assigned_by   uuid references profiles(id) on delete set null;
alter table sessions add column if not exists responded_at  timestamptz;
alter table sessions add column if not exists response_note text;
alter table sessions add column if not exists proposed_at   timestamptz;
alter table sessions add column if not exists started_at    timestamptz;
alter table sessions add column if not exists ended_at      timestamptz;
create index if not exists sessions_status_idx on sessions(status, starts_at);
create index if not exists sessions_assigned_idx on sessions(assigned_by);

-- ---------- 3. Disponibilités hebdomadaires ----------
create table if not exists coach_availability (
  id          uuid primary key default gen_random_uuid(),
  coach_id    uuid not null references profiles(id) on delete cascade,
  weekday     smallint not null check (weekday between 1 and 7),   -- 1 = lundi … 7 = dimanche
  start_time  text not null check (start_time ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'),  -- 'HH:MM' (Agadir)
  end_time    text not null check (end_time ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'),
  created_at  timestamptz not null default now(),
  check (end_time > start_time)
);
create index if not exists coach_availability_idx on coach_availability(coach_id, weekday);

-- ---------- 4. Congés ----------
create table if not exists coach_time_off (
  id          uuid primary key default gen_random_uuid(),
  coach_id    uuid not null references profiles(id) on delete cascade,
  starts_on   date not null,
  ends_on     date not null,
  reason      text,
  created_at  timestamptz not null default now(),
  check (ends_on >= starts_on)
);
create index if not exists coach_time_off_idx on coach_time_off(coach_id, starts_on, ends_on);

-- ---------- 5. Fonctions d'aide ----------
-- is_staff(), is_manager(), can_see_client(), can_manage_client(), coach_has_session_with() :
-- définitions uniques dans v5-roles.sql / v5-securite.sql (les anciens doublons d'ici ignoraient
-- les comptes désactivés et ont été retirés).

-- ---------- 6. RLS ----------
alter table coach_availability enable row level security;
alter table coach_time_off     enable row level security;

-- Disponibilités : tout le personnel lit ; chaque coach gère les siennes ; les managers gèrent tout
drop policy if exists "availability read" on coach_availability;
create policy "availability read" on coach_availability for select using (public.is_staff());
drop policy if exists "availability write" on coach_availability;
create policy "availability write" on coach_availability for all
  using (public.is_manager() or (public.is_staff() and coach_id = auth.uid()))
  with check (public.is_manager() or (public.is_staff() and coach_id = auth.uid()));

drop policy if exists "time off read" on coach_time_off;
create policy "time off read" on coach_time_off for select using (public.is_staff());
drop policy if exists "time off write" on coach_time_off;
create policy "time off write" on coach_time_off for all
  using (public.is_manager() or (public.is_staff() and coach_id = auth.uid()))
  with check (public.is_manager() or (public.is_staff() and coach_id = auth.uid()));

-- Séances, exercices de séance et lecture des clients : politiques définies dans v5-securite.sql
-- (managers : tout ; coach : création seulement pour ses clients, mise à jour de ses propres séances).
-- Anciennes politiques retirées : « sessions own coach » (FOR ALL) laissait un coach créer une séance
-- pour n'importe quel client et obtenir ainsi l'accès à son dossier.
drop policy if exists "sessions own coach" on sessions;
drop policy if exists "exercises planning" on session_exercises;
drop policy if exists "clients read planning" on clients;

-- Profils : le personnel voit déjà tous les profils (« profiles read » utilise is_staff)

-- =============================================================
-- Types de séance (liste gérée : Séances → Types de séance)
-- =============================================================
create table if not exists session_types (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  duration_min int,
  color        text,
  active       boolean not null default true,
  position     int not null default 0,
  created_at   timestamptz not null default now()
);
create unique index if not exists session_types_name_idx on session_types (lower(name));
alter table session_types enable row level security;
drop policy if exists "session_types read" on session_types;
create policy "session_types read" on session_types for select using (public.is_staff());
-- Tout le personnel peut ajouter un type depuis un formulaire ; seuls admin / head coach modifient ou suppriment
drop policy if exists "session_types insert" on session_types;
create policy "session_types insert" on session_types for insert with check (public.is_staff());
drop policy if exists "session_types manage" on session_types;
create policy "session_types manage" on session_types for update using (public.is_manager()) with check (public.is_manager());
drop policy if exists "session_types delete" on session_types;
create policy "session_types delete" on session_types for delete using (public.is_manager());


-- ################ v5-planning-2.sql ################
-- =====================================================================
-- Gymora Coach — V5 planning (2) : prix INDICATIF des séances, index du planning
-- Idempotent. Ordre d'exécution :
--   schema → v5-roles → v5-planning → v5-planning-2 → v5-bilan → health-data → reclamations → v5-securite
-- Ce fichier ne crée AUCUNE politique RLS et ne redéfinit aucune fonction d'aide
-- (is_staff, is_manager, can_see_client… sont dans v5-securite.sql).
-- =====================================================================

-- 1. Prix indicatif par défaut d'un type de séance (DH). Information seulement : aucun paiement.
alter table if exists session_types add column if not exists price_mad numeric(10,2);
do $$ begin
  alter table session_types add constraint session_types_price_positive check (price_mad is null or price_mad >= 0);
exception when duplicate_object or undefined_table then null; end $$;

-- 2. Prix indicatif d'une séance (pré-rempli depuis le type, modifiable). Information seulement.
alter table if exists sessions add column if not exists price_mad numeric(10,2);
do $$ begin
  alter table sessions add constraint sessions_price_positive check (price_mad is null or price_mad >= 0);
exception when duplicate_object or undefined_table then null; end $$;

-- Valeurs par défaut des types existants (seulement si aucun prix n'est encore saisi)
update session_types set price_mad = case
    when name ilike '%duo%' then 400
    when name ilike '%bilan%' or name ilike '%évaluation%' or name ilike '%evaluation%' or name ilike '%découverte%' then 200
    when name ilike '%préparation%' then 350
    when name ilike '%mobilit%' or name ilike '%renforcement%' or name ilike '%pilates%' or name ilike '%cardio%' or name ilike '%circuit%' then 250
    when name ilike '%stretching%' then 150
    else 300
  end
where price_mad is null;

-- 3. Index utilisés par le contrôle des créneaux
--    (horaires proposés « réservés », cours collectifs d'un coach, demandes en ligne en attente)
create index if not exists sessions_proposed_idx on sessions (coach_id, proposed_at) where status = 'reportee';
create index if not exists sessions_coach_start_idx on sessions (coach_id, starts_at);
create index if not exists group_classes_coach_idx on group_classes (coach_id, starts_at) where cancelled = false;
create index if not exists booking_requests_pending_idx on booking_requests (wanted_at) where status = 'nouvelle';


-- ################ v5-bilan.sql ################
-- =============================================================
-- V5 : Bilan sportif & médical d'entrée (table sport_assessments)
--
-- ORDRE D'EXÉCUTION :
--   schema.sql → v5-roles.sql → v5-planning.sql → v5-planning-2.sql → v5-bilan.sql (CE FICHIER)
--   → health-data.sql → reclamations.sql → v5-securite.sql (toujours en dernier)
-- Dépend de is_staff(), is_manager(), can_see_client(), can_manage_client() (v5-roles.sql ;
-- référence : v5-securite.sql). Script idempotent (peut être relancé).
-- Colonnes explicites pour les signaux clés (filtres, tableaux de bord)
-- + réponses complètes dans `answers` (jsonb, format BilanAnswers de src/lib/types-bilan.ts).
-- Accès :
--   lecture        : tout le personnel (données médicales visibles par toute l'équipe) ; l'adhérent, les siens ;
--   création       : coach référent, manager, ou coach ayant une séance avec le client (can_see_client) ;
--                    l'adhérent peut déposer le sien (statut « a_valider ») ;
--   modification   : coach référent, auteur du bilan ou manager (admin / head coach) ;
--   suppression    : managers uniquement.
-- =============================================================

create table if not exists public.sport_assessments (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references public.clients(id) on delete cascade,
  created_by uuid references public.profiles(id) on delete set null,
  done_on date not null default current_date,
  status text not null default 'valide' check (status in ('valide', 'a_valider')),
  validated_by uuid references public.profiles(id) on delete set null,
  validated_at timestamptz,
  risk_level text not null default 'vert' check (risk_level in ('vert', 'orange', 'rouge')),
  risk_flags text[] not null default '{}',
  parq_positive boolean not null default false,
  surgery boolean not null default false,
  surgery_recent boolean not null default false,
  diabetes text not null default 'non' check (diabetes in ('non', 'type1', 'type2', 'prediabete')),
  smoker text not null default 'non' check (smoker in ('non', 'ancien', 'occasionnel', 'regulier')),
  alcohol text not null default 'non' check (alcohol in ('non', 'occasionnel', 'regulier')),
  hypertension boolean not null default false,
  cardiac boolean not null default false,
  pregnant boolean not null default false,
  answers jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Colonnes ajoutées après coup (si une première version de la table existe déjà)
alter table public.sport_assessments add column if not exists surgery_recent boolean not null default false;
alter table public.sport_assessments add column if not exists pregnant boolean not null default false;
alter table public.sport_assessments add column if not exists updated_at timestamptz not null default now();

create index if not exists sport_assessments_client on public.sport_assessments (client_id, done_on desc);
create index if not exists sport_assessments_risk on public.sport_assessments (risk_level);
create index if not exists sport_assessments_pending on public.sport_assessments (status) where status = 'a_valider';

-- Ancien doublon conservé pour compatibilité : appelle la fonction canonique is_staff().
create or replace function public.bilan_is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_staff()
$$;

-- L'adhérent connecté est-il le titulaire de ce dossier client ?
create or replace function public.bilan_is_own_client(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from clients c where c.id = cid and c.user_id = auth.uid())
$$;

alter table public.sport_assessments enable row level security;

drop policy if exists "sport_assessments read" on public.sport_assessments;
create policy "sport_assessments read" on public.sport_assessments for select
  using (public.is_staff() or public.bilan_is_own_client(client_id));

drop policy if exists "sport_assessments staff insert" on public.sport_assessments;
create policy "sport_assessments staff insert" on public.sport_assessments for insert
  with check (public.is_staff() and public.can_see_client(client_id) and created_by = auth.uid());

-- L'adhérent dépose son propre questionnaire, forcément « à valider »
drop policy if exists "sport_assessments member insert" on public.sport_assessments;
create policy "sport_assessments member insert" on public.sport_assessments for insert
  with check (
    public.bilan_is_own_client(client_id)
    and status = 'a_valider'
    and created_by = auth.uid()
    and validated_by is null
  );

-- Modification / validation : coach référent, auteur du bilan ou manager
drop policy if exists "sport_assessments staff update" on public.sport_assessments;
create policy "sport_assessments staff update" on public.sport_assessments for update
  using (public.is_staff() and (public.can_manage_client(client_id) or created_by = auth.uid()))
  with check (public.is_staff() and (public.can_manage_client(client_id) or created_by = auth.uid()));

-- Suppression : managers (admin / head coach) uniquement
drop policy if exists "sport_assessments staff delete" on public.sport_assessments;
create policy "sport_assessments staff delete" on public.sport_assessments for delete
  using (public.is_manager());

-- Les noms des auteurs (historique) viennent de profiles, déjà lisibles par le personnel.


-- ################ health-data.sql ################
-- =============================================================
-- Santé connectée : données des montres (Apple Santé, Health Connect, Samsung Health)
-- et saisies manuelles. Une ligne = une valeur par jour, par métrique et par source.
--
-- ORDRE D'EXÉCUTION :
--   schema.sql → v5-roles.sql → v5-planning.sql → v5-planning-2.sql → v5-bilan.sql
--   → health-data.sql (CE FICHIER) → reclamations.sql → v5-securite.sql (toujours en dernier)
-- Utilise can_see_client (référence : v5-securite.sql).
-- =============================================================

create table if not exists public.health_samples (
  id uuid primary key,                -- identifiant stable calculé par l'application (client|jour|métrique|source)
  client_id uuid not null references public.clients(id) on delete cascade,
  day date not null,                  -- jour local ; sommeil = jour du réveil
  metric text not null check (metric in ('sleep','steps','hr_resting','hr_avg','active_kcal','vo2max','weight')),
  value numeric not null,             -- sleep en minutes, steps en pas, hr en bpm, kcal, mL/kg/min, kg
  unit text not null,
  source text not null check (source in ('apple_health','health_connect','samsung_health','manuel')),
  details jsonb,                      -- phases de sommeil {deep, light, rem, awake, in_bed, bed, wake}, FC {min, max}
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (client_id, day, metric, source)
);

create index if not exists health_samples_client_day on public.health_samples (client_id, metric, day desc);
create index if not exists health_samples_client_created on public.health_samples (client_id, created_at desc);

alter table public.health_samples enable row level security;

-- Lecture et écriture : le coach du client, un admin, ou l'adhérent lui-même
drop policy if exists "health_samples read" on public.health_samples;
create policy "health_samples read" on public.health_samples for select using (public.can_see_client(client_id));
drop policy if exists "health_samples write" on public.health_samples;
create policy "health_samples write" on public.health_samples for all
  using (public.can_see_client(client_id))
  with check (public.can_see_client(client_id));

-- =============================================================
-- Jetons personnels pour l'application mobile (POST /api/health/sync)
-- Seule l'empreinte SHA-256 du jeton est stockée. L'API lit cette table avec la clé service-role.
-- =============================================================
create table if not exists public.health_tokens (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references public.clients(id) on delete cascade,
  created_by uuid references public.profiles(id) on delete set null,
  token_hash text not null unique,
  label text,
  created_at timestamptz not null default now(),
  last_used_at timestamptz
);

create index if not exists health_tokens_client on public.health_tokens (client_id);

alter table public.health_tokens enable row level security;

drop policy if exists "health_tokens read" on public.health_tokens;
create policy "health_tokens read" on public.health_tokens for select using (public.can_see_client(client_id));
drop policy if exists "health_tokens insert" on public.health_tokens;
create policy "health_tokens insert" on public.health_tokens for insert
  with check (public.can_see_client(client_id) and created_by = auth.uid());
drop policy if exists "health_tokens delete" on public.health_tokens;
create policy "health_tokens delete" on public.health_tokens for delete using (public.can_see_client(client_id));


-- ################ reclamations.sql ################
-- Réclamations envoyées via le QR code de la salle (page publique /signaler)
-- À exécuter une fois dans Supabase › SQL Editor. L'envoi public passe par SUPABASE_SERVICE_ROLE_KEY côté serveur.
create table if not exists public.reclamations (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  category text not null check (category in ('panne', 'proprete', 'securite', 'service', 'autre')),
  location text,
  description text not null,
  contact_name text,
  contact_phone text,
  photo text, -- image compressée (data URL JPEG, < 700 Ko)
  status text not null default 'nouvelle' check (status in ('nouvelle', 'en_cours', 'resolue')),
  task_id uuid references public.tasks(id) on delete set null,
  resolved_at timestamptz
);
create index if not exists reclamations_created_idx on public.reclamations (created_at desc);

alter table public.reclamations enable row level security;

-- L'équipe (admin, coach) lit et met à jour ; personne d'autre.
drop policy if exists "reclamations staff" on public.reclamations;
create policy "reclamations staff" on public.reclamations for all
  using (exists (select 1 from public.profiles p where p.id = auth.uid() and p.role in ('admin', 'coach')))
  with check (exists (select 1 from public.profiles p where p.id = auth.uid() and p.role in ('admin', 'coach')));

-- Secours si la clé service n'est pas configurée : les visiteurs peuvent seulement créer une réclamation.
drop policy if exists "reclamations public insert" on public.reclamations;
create policy "reclamations public insert" on public.reclamations for insert to anon with check (status = 'nouvelle');


-- ################ v5-securite.sql ################
-- =============================================================
-- Gymora Coach — V5 : sécurité (rôles, liens profil ↔ données, règles de la base)
--
-- ORDRE D'EXÉCUTION (éditeur SQL Supabase) :
--   schema.sql → v5-roles.sql → v5-planning.sql → v5-planning-2.sql → v5-bilan.sql
--   → health-data.sql → reclamations.sql → v5-securite.sql (CE FICHIER, TOUJOURS EN DERNIER)
--
-- ⚠ Si schema.sql (ou un autre script) est relancé, relancer ensuite v5-roles.sql puis CE fichier :
--   schema.sql redéfinit des fonctions et politiques avec d'anciennes règles (sans head coach ni
--   comptes désactivés).
--
-- Idempotent : peut être relancé sans risque. Les comparaisons de rôle / statut se font en texte
-- (role::text), ce qui fonctionne même juste après l'ajout d'une valeur d'enum.
--
-- Contenu :
--   1. Fonctions d'aide CANONIQUES (une seule définition de référence, utilisée partout)
--   2. Protection des profils (rôle, activation, dernier admin, passation, dossier adhérent)
--   3. Intégrité des liens : clients.coach_id / clients.user_id / sessions.coach_id
--   4. Clés étrangères : historique conservé, auteurs alignés sur profiles(id)
--   5. Politiques RLS des clients, séances et exercices de séance
--   6. Réclamations : celles des coachs (privées : auteur + managers) et celles de la salle (QR code)
-- =============================================================

-- ---------- 1. Fonctions d'aide canoniques ----------
-- Toutes exigent un compte actif (profiles.active = true) pour les droits du personnel.

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role::text = 'admin' and active from profiles where id = auth.uid()), false)
$$;

-- Admin ou head coach : voient tous les clients, affectent les séances, gèrent les dossiers de l'équipe
create or replace function public.is_manager() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role::text in ('admin', 'head_coach') and active from profiles where id = auth.uid()), false)
$$;

-- Personnel : admin, head coach ou coach
create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role::text in ('admin', 'head_coach', 'coach') and active from profiles where id = auth.uid()), false)
$$;

-- Le profil `pid` est-il un membre ACTIF de l'équipe ? (utilisé par les déclencheurs d'intégrité)
create or replace function public.is_active_staff_profile(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from profiles p
    where p.id = pid and p.role::text in ('admin', 'head_coach', 'coach') and coalesce(p.active, true)
  )
$$;

-- Le membre du personnel connecté a une séance (affectée / acceptée / réalisée…) avec ce client.
-- Les séances refusées ou annulées ne donnent pas accès au dossier.
create or replace function public.coach_has_session_with(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_staff() and exists (
    select 1 from sessions s
    where s.client_id = cid and s.coach_id = auth.uid() and s.status::text not in ('refusee', 'annulee')
  )
$$;

-- VOIR un dossier client : un manager, le coach référent, un coach qui a une séance avec ce client,
-- ou l'adhérent lui-même (compte relié).
create or replace function public.can_see_client(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_manager()
    or exists (select 1 from clients c where c.id = cid and c.user_id = auth.uid())
    or (public.is_staff() and exists (select 1 from clients c where c.id = cid and c.coach_id = auth.uid()))
    or public.coach_has_session_with(cid)
$$;

-- GÉRER un dossier client (écrire) : le coach référent (actif) ou un manager.
create or replace function public.can_manage_client(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_manager() or (
    public.is_staff() and exists (select 1 from clients c where c.id = cid and c.coach_id = auth.uid())
  )
$$;

-- Anciens doublons conservés pour compatibilité : ils appellent désormais les fonctions canoniques.
create or replace function public.bilan_is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_staff()
$$;

-- ---------- 2. Protection des profils ----------
-- • Seul un admin change : rôle, activation, pourcentages (colonnes conservées), e-mail.
-- • Il reste toujours au moins un admin actif.
-- • Passation : un membre de l'équipe ne peut être désactivé ou repassé adhérent tant qu'il suit
--   des clients actifs ou des séances à venir (l'Espace admin les transfère d'abord).
-- • Un adhérent promu dans l'équipe ne doit plus être relié à un dossier client.
-- auth.uid() nul = clé service-role ou éditeur SQL : opérations d'administration autorisées.
create or replace function public.protect_role() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  was_staff boolean;
  is_staff_now boolean;
begin
  was_staff := old.role::text in ('admin', 'head_coach', 'coach');
  is_staff_now := new.role::text in ('admin', 'head_coach', 'coach');
  if auth.uid() is not null and not public.is_admin() then
    if new.role is distinct from old.role then
      raise exception 'Seul un admin peut changer un rôle' using errcode = 'insufficient_privilege';
    end if;
    if new.active is distinct from old.active
       or new.coach_pct is distinct from old.coach_pct
       or new.sales_pct is distinct from old.sales_pct then
      raise exception 'Seul un admin peut modifier l''activation d''un compte' using errcode = 'insufficient_privilege';
    end if;
    if new.email is distinct from old.email then
      new.email := old.email;
    end if;
  end if;

  if old.role::text = 'admin' and coalesce(old.active, true)
     and (new.role::text <> 'admin' or not coalesce(new.active, true))
     and not exists (
       select 1 from profiles p
       where p.id <> old.id and p.role::text = 'admin' and coalesce(p.active, true)
     ) then
    raise exception 'Il doit rester au moins un administrateur actif';
  end if;

  if was_staff and coalesce(old.active, true) and (not is_staff_now or not coalesce(new.active, true)) then
    if exists (select 1 from clients c where c.coach_id = old.id and c.status::text <> 'termine') then
      raise exception 'Ce coach suit encore des clients actifs : transfère-les à un autre coach avant de le désactiver ou de le retirer de l''équipe';
    end if;
    if exists (
      select 1 from sessions s
      where s.coach_id = old.id and s.status::text in ('planifiee', 'acceptee', 'reportee') and s.starts_at >= now()
    ) then
      raise exception 'Ce coach a encore des séances à venir : transfère-les à un autre coach avant de le désactiver ou de le retirer de l''équipe';
    end if;
  end if;

  if not was_staff and is_staff_now and exists (select 1 from clients c where c.user_id = old.id) then
    raise exception 'Ce compte est relié à un dossier client : délie-le avant de passer le compte dans l''équipe';
  end if;
  return new;
end $$;

drop trigger if exists profiles_protect_role on profiles;
create trigger profiles_protect_role
  before update on profiles
  for each row execute function public.protect_role();

-- ---------- 3. Intégrité des liens ----------
-- clients.coach_id : toujours un membre ACTIF de l'équipe (vérifié à la création et à chaque changement ;
--   les clients archivés d'un ancien coach gardent leur historique).
-- Seuls les managers changent coach_id ou user_id (relier / délier le compte adhérent).
-- user_id ne peut pointer que vers un compte adhérent (role = client).
-- Nom choisi pour s'exécuter AVANT clients_link_account (ordre alphabétique des déclencheurs BEFORE) :
-- la liaison automatique par e-mail (schema.sql) reste donc possible à la création.
create or replace function public.guard_client_links() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  uid uuid;
  privileged boolean;
begin
  uid := auth.uid();
  privileged := uid is null or public.is_manager();
  if tg_op = 'INSERT' or new.coach_id is distinct from old.coach_id then
    if not public.is_active_staff_profile(new.coach_id) then
      raise exception 'Le coach référent doit être un membre actif de l''équipe (admin, head coach ou coach)'
        using errcode = 'check_violation';
    end if;
    if tg_op = 'UPDATE' and not privileged then
      raise exception 'Seuls l''admin et le head coach peuvent changer le coach référent d''un client'
        using errcode = 'insufficient_privilege';
    end if;
  end if;

  if (tg_op = 'INSERT' and new.user_id is not null)
     or (tg_op = 'UPDATE' and new.user_id is distinct from old.user_id) then
    if new.user_id is not null
       and not exists (select 1 from profiles p where p.id = new.user_id and p.role::text = 'client') then
      raise exception 'Un dossier client ne peut être relié qu''à un compte adhérent' using errcode = 'check_violation';
    end if;
    -- Exception : liaison automatique du compte qui vient de confirmer son e-mail (link_client_account)
    if not privileged and not (tg_op = 'UPDATE' and old.user_id is null and new.user_id = uid) then
      raise exception 'Seuls l''admin et le head coach peuvent relier ou délier le compte d''un client'
        using errcode = 'insufficient_privilege';
    end if;
  end if;
  return new;
end $$;

drop trigger if exists clients_guard_links on clients;
create trigger clients_guard_links
  before insert or update of coach_id, user_id on clients
  for each row execute function public.guard_client_links();

-- sessions.coach_id : toujours un membre ACTIF de l'équipe (création ou réaffectation).
create or replace function public.guard_session_coach() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (tg_op = 'INSERT' or new.coach_id is distinct from old.coach_id)
     and not public.is_active_staff_profile(new.coach_id) then
    raise exception 'La séance doit être affectée à un membre actif de l''équipe' using errcode = 'check_violation';
  end if;
  return new;
end $$;

drop trigger if exists sessions_guard_coach on sessions;
create trigger sessions_guard_coach
  before insert or update of coach_id on sessions
  for each row execute function public.guard_session_coach();

-- ---------- 4. Clés étrangères ----------
-- • sessions.client_id : ON DELETE RESTRICT (l'application archive les clients ; supprimer un client
--   ne doit pas effacer silencieusement son historique de séances).
-- • Auteurs (created_by / validated_by) des bilans sportifs et de la santé connectée : alignés sur
--   profiles(id) ON DELETE SET NULL, comme le reste du schéma (au lieu de auth.users).
do $$
declare
  specs text[] := array[
    ['sessions',          'client_id',    'clients',  'restrict'],
    ['sport_assessments', 'created_by',   'profiles', 'set null'],
    ['sport_assessments', 'validated_by', 'profiles', 'set null'],
    ['health_samples',    'created_by',   'profiles', 'set null'],
    ['health_tokens',     'created_by',   'profiles', 'set null']
  ];
  spec text[];
  tbl regclass;
  att smallint;
  r record;
begin
  foreach spec slice 1 in array specs loop
    tbl := to_regclass('public.' || spec[1]);
    if tbl is null then continue; end if;
    select a.attnum into att from pg_attribute a where a.attrelid = tbl and a.attname = spec[2] and not a.attisdropped;
    if att is null then continue; end if;
    -- Références orphelines (compte Auth sans profil) : remises à null avant la nouvelle contrainte
    if spec[3] = 'profiles' then
      execute format(
        'update public.%I t set %I = null where t.%I is not null and not exists (select 1 from public.profiles p where p.id = t.%I)',
        spec[1], spec[2], spec[2], spec[2]);
    end if;
    for r in
      select c.conname from pg_constraint c
      where c.conrelid = tbl and c.contype = 'f' and c.conkey = array[att]
    loop
      execute format('alter table public.%I drop constraint %I', spec[1], r.conname);
    end loop;
    execute format('alter table public.%I add constraint %I foreign key (%I) references public.%I(id) on delete %s',
      spec[1], spec[1] || '_' || spec[2] || '_fkey', spec[2], spec[3], spec[4]);
  end loop;
end $$;

-- ---------- 5. Politiques RLS ----------
-- Clients
drop policy if exists "clients read" on clients;
drop policy if exists "clients read planning" on clients;   -- ancien doublon (v5-planning), couvert par can_see_client
create policy "clients read" on clients for select using (public.can_see_client(id));

drop policy if exists "clients insert" on clients;
create policy "clients insert" on clients for insert
  with check (public.is_staff() and (coach_id = auth.uid() or public.is_manager()));

-- Le coach référent modifie le dossier sans pouvoir le confier à un autre (with check) ;
-- coach_id / user_id : managers uniquement (déclencheur clients_guard_links).
drop policy if exists "clients update" on clients;
create policy "clients update" on clients for update
  using (public.can_manage_client(id))
  with check (public.is_manager() or (public.is_staff() and coach_id = auth.uid()));

-- Pas de suppression depuis l'application (archivage = statut « termine »). Admin uniquement,
-- et refusée tant que le client a des séances (ON DELETE RESTRICT).
drop policy if exists "clients delete" on clients;
create policy "clients delete" on clients for delete using (public.is_admin());

-- Séances
drop policy if exists "sessions read" on sessions;
drop policy if exists "sessions write" on sessions;        -- schema.sql / v5-roles (FOR ALL trop large)
drop policy if exists "sessions manager" on sessions;
drop policy if exists "sessions own coach" on sessions;    -- v5-planning (FOR ALL : un coach pouvait créer une séance pour n'importe quel client)
drop policy if exists "sessions coach insert" on sessions;
drop policy if exists "sessions coach update" on sessions;

create policy "sessions read" on sessions for select
  using (public.can_see_client(client_id) or (public.is_staff() and coach_id = auth.uid()));

-- Managers : tout (créer, affecter à n'importe quel coach, réaffecter, supprimer)
create policy "sessions manager" on sessions for all
  using (public.is_manager())
  with check (public.is_manager());

-- Coach : crée une séance pour lui-même et seulement pour un client qu'il gère
create policy "sessions coach insert" on sessions for insert
  with check (public.is_staff() and coach_id = auth.uid() and public.can_manage_client(client_id));

-- Coach : met à jour uniquement ses propres séances, sans pouvoir les confier à un autre coach.
-- (Pas de suppression pour un coach : il annule la séance.)
create policy "sessions coach update" on sessions for update
  using (public.is_staff() and coach_id = auth.uid())
  with check (public.is_staff() and coach_id = auth.uid());

-- Exercices des séances : lecture comme la séance ; écriture par le coach de la séance ou un manager
drop policy if exists "exercises read" on session_exercises;
drop policy if exists "exercises write" on session_exercises;
drop policy if exists "exercises planning" on session_exercises;
create policy "exercises read" on session_exercises for select
  using (exists (
    select 1 from sessions s where s.id = session_id
      and (public.can_see_client(s.client_id) or (public.is_staff() and s.coach_id = auth.uid()))
  ));
create policy "exercises write" on session_exercises for all
  using (exists (
    select 1 from sessions s where s.id = session_id
      and (public.is_manager() or (public.is_staff() and s.coach_id = auth.uid()))
  ))
  with check (exists (
    select 1 from sessions s where s.id = session_id
      and (public.is_manager() or (public.is_staff() and s.coach_id = auth.uid()))
  ));

-- Bilans sportifs : politiques dans v5-bilan.sql (lecture : tout le personnel ; modification : coach
-- référent, auteur ou manager ; suppression : managers). Elles utilisent les fonctions ci-dessus.

-- ---------- 6. Réclamations (salle + coachs) ----------
-- source = 'adherent' : signalement public via le QR code (page /signaler) ;
-- source = 'coach'    : réclamation d'un coach à la direction, visible par son auteur et les managers.
alter table public.reclamations add column if not exists source text not null default 'adherent';
alter table public.reclamations add column if not exists author_id uuid references public.profiles(id) on delete set null;
alter table public.reclamations add column if not exists client_id uuid references public.clients(id) on delete set null;
alter table public.reclamations add column if not exists urgent boolean not null default false;
alter table public.reclamations add column if not exists response text;
alter table public.reclamations add column if not exists responded_by uuid references public.profiles(id) on delete set null;
alter table public.reclamations add column if not exists responded_at timestamptz;

alter table public.reclamations drop constraint if exists reclamations_source_check;
alter table public.reclamations add constraint reclamations_source_check check (source in ('adherent', 'coach'));
alter table public.reclamations drop constraint if exists reclamations_category_check;
alter table public.reclamations add constraint reclamations_category_check check (category in (
  'panne', 'proprete', 'securite', 'service', 'autre',                 -- salle (QR code)
  'client', 'planning', 'materiel', 'equipe', 'administratif'          -- coachs
));
create index if not exists reclamations_source_idx on public.reclamations (source, status);

-- Remplace l'ancienne politique (admin + coach, sans head coach ni comptes désactivés)
drop policy if exists "reclamations staff" on public.reclamations;
drop policy if exists "reclamations read" on public.reclamations;
drop policy if exists "reclamations coach insert" on public.reclamations;
drop policy if exists "reclamations update" on public.reclamations;
drop policy if exists "reclamations delete" on public.reclamations;

-- Lecture : managers tout ; coachs les signalements de la salle + leurs propres réclamations
create policy "reclamations read" on public.reclamations for select
  using (public.is_manager() or (public.is_staff() and (source = 'adherent' or author_id = auth.uid())));

-- Création depuis l'application : un membre de l'équipe, en son nom, en statut « nouvelle »
create policy "reclamations coach insert" on public.reclamations for insert
  with check (public.is_staff() and source = 'coach' and author_id = auth.uid() and status = 'nouvelle' and response is null);

-- Traitement : la salle par toute l'équipe ; les réclamations de coach par les managers seulement
create policy "reclamations update" on public.reclamations for update
  using (public.is_manager() or (public.is_staff() and source = 'adherent'))
  with check (public.is_manager() or (public.is_staff() and source = 'adherent'));

create policy "reclamations delete" on public.reclamations for delete using (public.is_admin());

-- « reclamations public insert » (visiteurs, reclamations.sql) reste en place : il ne crée que des
-- signalements 'adherent' (valeur par défaut). On le resserre pour l'empêcher de se faire passer pour un coach.
drop policy if exists "reclamations public insert" on public.reclamations;
create policy "reclamations public insert" on public.reclamations for insert to anon
  with check (status = 'nouvelle' and source = 'adherent' and author_id is null and response is null);

-- ---------- Vérifications ----------
-- select proname from pg_proc where proname in ('is_admin','is_manager','is_staff','can_see_client','can_manage_client');
-- select tgname from pg_trigger where tgname in ('profiles_protect_role','clients_guard_links','sessions_guard_coach');
-- select policyname, cmd from pg_policies where tablename in ('clients','sessions','session_exercises','reclamations') order by 1;


-- ################ v5-controle.sql ################
-- =============================================================
-- Gymora Coach · V5 · Contrôle à distance (Gymora Lady)
-- La direction ne peut pas entrer dans l'espace 100 % femmes : le contrôle des coachs
-- se fait par trois preuves que la coach ne peut pas fabriquer seule :
--   1. le POINTAGE (arrivée / départ) avec le code QR qui change toutes les 30 s
--      sur l'écran de l'accueil (borne) ;
--   2. la CONFIRMATION de chaque séance réalisée par la cliente ;
--   3. l'AVIS de la cliente (note + commentaire), visible par la direction seulement.
--
-- ORDRE D'EXÉCUTION :
--   schema → v5-roles → v5-planning → v5-planning-2 → v5-bilan → health-data → reclamations
--   → v5-securite → v5-controle (CE FICHIER, en tout dernier)
-- Script idempotent : peut être relancé sans risque.
-- Variable serveur à ajouter : POINTAGE_SECRET (texte aléatoire, au moins 32 caractères).
-- =============================================================

-- ---------- 1. Espace de chaque membre de l'équipe ----------
alter table profiles add column if not exists espace text not null default 'mixte';
do $$ begin
  alter table profiles add constraint profiles_espace_check check (espace in ('mixte', 'lady'));
exception when duplicate_object then null; end $$;

-- Seul l'admin change l'espace d'un coach (une coach ne peut pas sortir seule du contrôle Lady)
create or replace function public.guard_profile_espace() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.espace is distinct from old.espace and auth.uid() is not null and not public.is_admin() then
    raise exception 'Seul l''administrateur change l''espace (Mixte / Lady) d''un coach'
      using errcode = 'insufficient_privilege';
  end if;
  return new;
end $$;
drop trigger if exists profiles_guard_espace on profiles;
create trigger profiles_guard_espace before update of espace on profiles
  for each row execute function public.guard_profile_espace();

-- ---------- 2. Gymora Lady : jamais d'adhérent homme chez une coach Lady ----------
create or replace function public.coach_is_lady(p_coach uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles p where p.id = p_coach and p.espace = 'lady');
$$;

create or replace function public.guard_lady_client() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.sex = 'H' and public.coach_is_lady(new.coach_id) then
    raise exception 'Moov''Up Lady est un espace 100 %% femmes : un adhérent homme ne peut pas être suivi par une coach Lady'
      using errcode = 'check_violation';
  end if;
  return new;
end $$;
drop trigger if exists clients_guard_lady on clients;
create trigger clients_guard_lady before insert or update of coach_id, sex on clients
  for each row execute function public.guard_lady_client();

create or replace function public.guard_lady_session() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.coach_is_lady(new.coach_id)
     and exists (select 1 from clients c where c.id = new.client_id and c.sex = 'H') then
    raise exception 'Moov''Up Lady est un espace 100 %% femmes : séance impossible avec un adhérent homme'
      using errcode = 'check_violation';
  end if;
  return new;
end $$;
drop trigger if exists sessions_guard_lady on sessions;
create trigger sessions_guard_lady before insert or update of coach_id, client_id on sessions
  for each row execute function public.guard_lady_session();

-- ---------- 3. Pointage des coachs ----------
-- Écrit UNIQUEMENT par le serveur (clé service) après vérification du code de la borne :
-- aucune politique d'insertion pour les comptes, un coach ne peut donc pas pointer « à distance ».
create table if not exists coach_pointages (
  id          uuid primary key default gen_random_uuid(),
  coach_id    uuid not null references profiles(id) on delete cascade,
  espace      text not null default 'mixte' check (espace in ('mixte', 'lady')),
  kind        text not null check (kind in ('arrivee', 'depart')),
  at          timestamptz not null default now(),
  method      text not null default 'code' check (method in ('qr', 'code')),
  created_at  timestamptz not null default now()
);
create index if not exists coach_pointages_idx on coach_pointages(coach_id, at desc);
create index if not exists coach_pointages_day_idx on coach_pointages(espace, at);

alter table coach_pointages enable row level security;
drop policy if exists "pointages read" on coach_pointages;
create policy "pointages read" on coach_pointages for select
  using (public.is_manager() or (public.is_staff() and coach_id = auth.uid()));
drop policy if exists "pointages delete" on coach_pointages;
create policy "pointages delete" on coach_pointages for delete using (public.is_admin());

-- ---------- 4. Confirmation et avis des clientes ----------
-- La cliente confirme que la séance a eu lieu (ou non) et peut laisser une note.
-- Lu par la direction et par la cliente elle-même ; JAMAIS par les coachs.
create table if not exists session_feedback (
  id          uuid primary key default gen_random_uuid(),
  session_id  uuid not null unique references sessions(id) on delete cascade,
  client_id   uuid not null references clients(id) on delete cascade,
  coach_id    uuid not null references profiles(id) on delete cascade,
  happened    boolean not null,
  rating      smallint check (rating between 1 and 5),
  comment     text check (char_length(comment) <= 1000),
  created_at  timestamptz not null default now()
);
create index if not exists session_feedback_coach_idx on session_feedback(coach_id, created_at desc);

alter table session_feedback enable row level security;
drop policy if exists "feedback read" on session_feedback;
create policy "feedback read" on session_feedback for select
  using (
    public.is_manager()
    or exists (select 1 from clients c where c.id = client_id and c.user_id = auth.uid())
  );
drop policy if exists "feedback client insert" on session_feedback;
create policy "feedback client insert" on session_feedback for insert
  with check (
    exists (
      select 1 from sessions s join clients c on c.id = s.client_id
      where s.id = session_id
        and s.client_id = session_feedback.client_id
        and s.coach_id = session_feedback.coach_id
        and s.status::text = 'realisee'
        and c.user_id = auth.uid()
    )
  );
drop policy if exists "feedback delete" on session_feedback;
create policy "feedback delete" on session_feedback for delete using (public.is_admin());

-- ---------- Vérification ----------
-- select tgname from pg_trigger where tgname in ('profiles_guard_espace','clients_guard_lady','sessions_guard_lady');
-- select policyname, cmd from pg_policies where tablename in ('coach_pointages','session_feedback') order by 1;


-- ################ v5-realtime.sql ################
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
