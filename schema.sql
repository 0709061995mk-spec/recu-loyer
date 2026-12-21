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
  rent numeric not null default 0 check (rent >= 0),
  charges numeric not null default 0 check (charges >= 0),
  currency text default 'FCFA',
  due_day int not null default 5 check (due_day between 1 and 28),
  lease_start date, lease_end date,
  deposit numeric not null default 0 check (deposit >= 0),
  id_number text, emergency_contact text, notes text,
  active boolean default true,
  archived_at date,
  rent_effective_month date not null default date_trunc('month', current_date)::date
    check (extract(day from rent_effective_month) = 1),
  created_at timestamptz default now()
);

create table payments (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references profiles(id) on delete cascade,
  tenant_id uuid not null references tenants(id) on delete cascade,
  period text not null,                         -- ex. 2026-12
  amount numeric not null check (amount > 0),
  paid_on date not null default current_date,
  method text,
  receipt_no text not null,
  cancelled_at timestamptz,
  cancel_reason text,
  created_at timestamptz default now(),
  constraint payments_owner_receipt_no_key unique (owner_id, receipt_no),
  constraint payments_cancellation_fields_check check (
    (cancelled_at is null and cancel_reason is null)
    or (cancelled_at is not null and cancel_reason is not null and length(btrim(cancel_reason)) > 0)
  )
);

-- Fonctions utilitaires
create schema if not exists private;
revoke all on schema private from public, anon, authenticated, service_role;
grant usage on schema private to authenticated, supabase_auth_admin;

create table private.receipt_counters (
  owner_id uuid not null references public.profiles(id) on delete cascade,
  receipt_year integer not null,
  last_number bigint not null check (last_number > 0),
  primary key (owner_id, receipt_year)
);
alter table private.receipt_counters enable row level security;
revoke all on table private.receipt_counters from public, anon, authenticated, service_role;

create table tenant_rent_history (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references tenants(id) on delete cascade,
  owner_id uuid not null references profiles(id) on delete cascade,
  effective_month date not null check (extract(day from effective_month) = 1),
  rent numeric not null check (rent >= 0),
  charges numeric not null check (charges >= 0),
  currency text default 'FCFA',
  created_at timestamptz not null default now(),
  constraint tenant_rent_history_tenant_month_key unique (tenant_id, effective_month)
);
create index if not exists rent_history_owner_tenant_effective_idx
  on tenant_rent_history (owner_id, tenant_id, effective_month, id);

create function private.next_receipt_no(p_owner_id uuid, p_paid_on date)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_year integer := extract(year from coalesce(p_paid_on, current_date))::integer;
  v_number bigint;
begin
  insert into private.receipt_counters(owner_id, receipt_year, last_number)
  values (p_owner_id, v_year, 1)
  on conflict (owner_id, receipt_year)
  do update set last_number = private.receipt_counters.last_number + 1
  returning last_number into v_number;

  return 'R-' || v_year::text || '-' || lpad(v_number::text, greatest(4, length(v_number::text)), '0');
end $$;
revoke all on function private.next_receipt_no(uuid, date) from public, anon, authenticated, service_role;

create function private.assign_payment_receipt_no()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.owner_id is null then new.owner_id := auth.uid(); end if;
  if new.paid_on is null then new.paid_on := current_date; end if;
  new.receipt_no := private.next_receipt_no(new.owner_id, new.paid_on);
  return new;
end $$;
revoke all on function private.assign_payment_receipt_no() from public, anon, authenticated, service_role;
create trigger payments_assign_receipt_no
before insert on payments
for each row execute function private.assign_payment_receipt_no();

create function private.capture_tenant_rent_history()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'UPDATE' then
    if new.rent_effective_month < date_trunc('month', current_date)::date then
      raise exception 'Le mois d’effet ne peut pas modifier un mois passé.';
    end if;
    if new.rent is not distinct from old.rent
       and new.charges is not distinct from old.charges
       and new.currency is not distinct from old.currency then
      return new;
    end if;
  end if;

  if new.rent_effective_month is null
     or extract(day from new.rent_effective_month) <> 1 then
    raise exception 'Le mois d’effet doit être le premier jour du mois.';
  end if;
  insert into public.tenant_rent_history
    (tenant_id, owner_id, effective_month, rent, charges, currency)
  values
    (new.id, new.owner_id, new.rent_effective_month, new.rent, new.charges, new.currency)
  on conflict (tenant_id, effective_month) do update
    set rent = excluded.rent,
        charges = excluded.charges,
        currency = excluded.currency;
  return new;
end $$;
revoke all on function private.capture_tenant_rent_history() from public, anon, authenticated, service_role;
create trigger tenants_capture_rent_history
after insert or update of rent, charges, currency on tenants
for each row execute function private.capture_tenant_rent_history();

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
alter table tenant_rent_history enable row level security;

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
            and cancelled_at is null and cancel_reason is null
              and exists (select 1 from public.tenants t
                          where t.id = payments.tenant_id and t.owner_id = (select auth.uid())));
create policy rent_history_select on tenant_rent_history for select to authenticated
  using (owner_id = (select auth.uid()));

revoke all on table profiles, tenants, payments from public, anon, authenticated;
revoke all on table tenant_rent_history from public, anon, authenticated, service_role;
grant select on table profiles to authenticated;
grant update (full_name, company, phone, address, logo_data, signature_data) on profiles to authenticated;
grant select, insert, update on table tenants to authenticated;
grant select, insert on table payments to authenticated;
grant select on table tenant_rent_history to authenticated;

create index if not exists tenants_owner_id_full_name_idx on tenants (owner_id, full_name);
create index if not exists tenants_owner_created_id_idx on tenants (owner_id, created_at, id);
create index if not exists payments_owner_id_created_at_idx on payments (owner_id, created_at);
create index if not exists payments_owner_created_id_idx on payments (owner_id, created_at, id);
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

create function public.cancel_payment(p_payment_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_owner_id uuid := auth.uid();
  v_cancelled_at timestamptz;
begin
  if v_owner_id is null then raise exception 'Connexion requise.' using errcode = '42501'; end if;
  if not private.is_subscribed() then raise exception 'Un abonnement actif est nécessaire.' using errcode = '42501'; end if;
  if p_reason is null or length(btrim(p_reason)) = 0 or length(btrim(p_reason)) > 500 then
    raise exception 'Le motif est obligatoire et limité à 500 caractères.';
  end if;

  select p.cancelled_at into v_cancelled_at
  from public.payments p
  where p.id = p_payment_id and p.owner_id = v_owner_id
  for update;
  if not found then raise exception 'Paiement introuvable.' using errcode = '42501'; end if;
  if v_cancelled_at is not null then raise exception 'Ce paiement est déjà annulé.' using errcode = '23505'; end if;

  update public.payments
  set cancelled_at = clock_timestamp(), cancel_reason = btrim(p_reason)
  where id = p_payment_id and owner_id = v_owner_id;
end $$;
revoke all on function public.cancel_payment(uuid, text) from public, anon, service_role;
grant execute on function public.cancel_payment(uuid, text) to authenticated;

-- ÉTAPE FINALE : après avoir créé VOTRE compte sur le site, remplacez l'e-mail ci-dessous et exécutez cette ligne
-- update profiles set is_admin = true where email = 'votre@email.com';
