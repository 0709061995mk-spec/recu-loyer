create table profiles (
  id uuid primary key references auth.users on delete cascade,
  email text, full_name text, company text, phone text, address text,
  logo_data text, signature_data text,
  plan text default 'essai',
  status text default 'active',               -- active | suspended
  expires_at date default (current_date + 14), -- essai gratuit de 14 jours
  is_admin boolean default false,
  created_at timestamptz default now()
);

create table tenants (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references profiles(id) on delete cascade,
  full_name text not null, phone text, email text,
  building text, unit text,
  rent numeric not null default 0, charges numeric not null default 0, currency text default 'FCFA',
  due_day int default 5,
  lease_start date, lease_end date, deposit numeric default 0,
  id_number text, emergency_contact text, notes text,
  active boolean default true,
  created_at timestamptz default now()
);

create table payments (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references profiles(id) on delete cascade,
  tenant_id uuid not null references tenants(id) on delete cascade,
  period text not null,                         -- ex. 2026-12
  amount numeric not null, paid_on date default current_date,
  method text, receipt_no text,
  created_at timestamptz default now()
);

-- Fonctions utilitaires
create schema if not exists private;
revoke all on schema private from public, anon, authenticated, service_role;
grant usage on schema private to authenticated, supabase_auth_admin;

create function private.is_admin()
returns boolean language sql stable security definer set search_path = '' as
$$ select coalesce((select p.is_admin from public.profiles p where p.id = (select auth.uid())), false) $$;

create function private.is_subscribed()
returns boolean language sql stable security definer set search_path = '' as
$$ select exists(select 1 from public.profiles p where p.id = (select auth.uid()) and p.status = 'active'
                 and (p.expires_at is null or p.expires_at >= current_date)) $$;

revoke all on function private.is_admin() from public, anon, authenticated, service_role;
revoke all on function private.is_subscribed() from public, anon, authenticated, service_role;
grant execute on function private.is_admin() to authenticated;
grant execute on function private.is_subscribed() to authenticated;

-- Création automatique du profil à l'inscription
create function private.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles(id, email, full_name, company, phone)
  values (
    new.id,
    new.email,
    new.raw_user_meta_data->>'full_name',
    new.raw_user_meta_data->>'company',
    new.raw_user_meta_data->>'phone'
  );
  return new;
end $$;
revoke all on function private.handle_new_user() from public, anon, authenticated, service_role;
grant execute on function private.handle_new_user() to supabase_auth_admin;
create trigger on_signup after insert on auth.users for each row execute function private.handle_new_user();

-- Sécurité (chacun ne voit que ses données)
alter table profiles enable row level security;
alter table tenants  enable row level security;
alter table payments enable row level security;

create policy p_select on profiles for select to authenticated
  using (id = (select auth.uid()) or (select private.is_admin()));
create policy p_update on profiles for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));

-- Lecture toujours possible ; écriture seulement si l'abonnement est actif
create policy t_select on tenants for select to authenticated
  using (owner_id = (select auth.uid()));
create policy t_insert on tenants for insert to authenticated
  with check (owner_id = (select auth.uid()) and (select private.is_subscribed()));
create policy t_update on tenants for update to authenticated
  using (owner_id = (select auth.uid()) and (select private.is_subscribed()))
  with check (owner_id = (select auth.uid()) and (select private.is_subscribed()));

create policy y_select on payments for select to authenticated
  using (owner_id = (select auth.uid()));
create policy y_insert on payments for insert to authenticated
  with check (owner_id = (select auth.uid()) and (select private.is_subscribed())
              and exists (select 1 from public.tenants t
                          where t.id = payments.tenant_id and t.owner_id = (select auth.uid())));

revoke all on table profiles, tenants, payments from public, anon, authenticated;
grant select on table profiles to authenticated;
grant update (full_name, company, phone, address, logo_data, signature_data) on profiles to authenticated;
grant select, insert, update on table tenants to authenticated;
grant select, insert on table payments to authenticated;

create index if not exists tenants_owner_id_full_name_idx on tenants (owner_id, full_name);
create index if not exists payments_owner_id_created_at_idx on payments (owner_id, created_at);
create index if not exists payments_tenant_id_idx on payments (tenant_id);

-- Seul l'administrateur peut changer un abonnement
create function public.admin_set_subscription(p_user uuid, p_status text, p_plan text, p_expires date)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'interdit' using errcode = '42501'; end if;
  if p_status is null or p_status not in ('active', 'suspended') then
    raise exception 'Statut d’abonnement invalide.';
  end if;
  if p_plan is null or p_plan not in ('essai', 'mensuel', 'annuel') then
    raise exception 'Formule d’abonnement invalide.';
  end if;
  update public.profiles set status = p_status, plan = p_plan, expires_at = p_expires where id = p_user;
  if not found then raise exception 'Profil introuvable.' using errcode = 'P0002'; end if;
end $$;
revoke all on function public.admin_set_subscription(uuid, text, text, date) from public, anon, service_role;
grant execute on function public.admin_set_subscription(uuid, text, text, date) to authenticated;

-- ÉTAPE FINALE : après avoir créé VOTRE compte sur le site, remplacez l'e-mail ci-dessous et exécutez cette ligne
-- update profiles set is_admin = true where email = 'votre@email.com';
