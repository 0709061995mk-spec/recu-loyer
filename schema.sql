-- À coller dans Supabase > SQL Editor > New query, puis cliquer sur "Run".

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
create function is_admin() returns boolean language sql security definer set search_path = public stable as
$$ select coalesce((select is_admin from profiles where id = auth.uid()), false) $$;

create function is_subscribed() returns boolean language sql security definer set search_path = public stable as
$$ select exists(select 1 from profiles where id = auth.uid() and status = 'active'
                 and (expires_at is null or expires_at >= current_date)) $$;

-- Création automatique du profil à l'inscription
create function handle_new_user() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into profiles(id, email, full_name, company, phone)
  values (
    new.id,
    new.email,
    new.raw_user_meta_data->>'full_name',
    new.raw_user_meta_data->>'company',
    new.raw_user_meta_data->>'phone'
  );
  return new;
end $$;
create trigger on_signup after insert on auth.users for each row execute function handle_new_user();

-- Sécurité (chacun ne voit que ses données)
alter table profiles enable row level security;
alter table tenants  enable row level security;
alter table payments enable row level security;

create policy p_select on profiles for select using (id = auth.uid() or is_admin());
create policy p_update on profiles for update using (id = auth.uid());
revoke update on profiles from authenticated;  -- le propriétaire ne peut pas modifier son abonnement lui-même
grant update (full_name, company, phone, address, logo_data, signature_data) on profiles to authenticated;

-- Lecture toujours possible ; écriture seulement si l'abonnement est actif
create policy t_select on tenants  for select using (owner_id = auth.uid());
create policy t_write  on tenants  for all    using (owner_id = auth.uid() and is_subscribed()) with check (owner_id = auth.uid() and is_subscribed());
create policy y_select on payments for select using (owner_id = auth.uid());
create policy y_write  on payments for all
  using (owner_id = auth.uid() and is_subscribed()
         and exists (select 1 from tenants t where t.id = payments.tenant_id and t.owner_id = auth.uid()))
  with check (owner_id = auth.uid() and is_subscribed()
              and exists (select 1 from tenants t where t.id = payments.tenant_id and t.owner_id = auth.uid()));

-- Seul l'administrateur peut changer un abonnement
create function admin_set_subscription(p_user uuid, p_status text, p_plan text, p_expires date)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'interdit'; end if;
  update profiles set status = p_status, plan = p_plan, expires_at = p_expires where id = p_user;
end $$;

-- ÉTAPE FINALE : après avoir créé VOTRE compte sur le site, remplacez l'e-mail ci-dessous et exécutez cette ligne
-- update profiles set is_admin = true where email = 'votre@email.com';
