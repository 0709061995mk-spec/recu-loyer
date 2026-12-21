begin;

do $$
declare
  v_duplicates text;
  v_invalid_tenants text;
  v_invalid_payments text;
  v_large_receipts text;
begin
  select string_agg(
    format('%s / %s (%s fois)', owner_id, receipt_no, occurrences),
    '; ' order by owner_id, receipt_no
  )
  into v_duplicates
  from (
    select owner_id, receipt_no, count(*) as occurrences
    from public.payments
    where receipt_no is not null and btrim(receipt_no) <> ''
    group by owner_id, receipt_no
    having count(*) > 1
    order by owner_id, receipt_no
    limit 20
  ) duplicates;

  if v_duplicates is not null then
    raise exception 'Doublons de numéros de reçu détectés (aucune donnée modifiée). Corrigez-les manuellement puis relancez la migration : %',
      v_duplicates using errcode = '23505';
  end if;

  select string_agg(format('%s (loyer %s, charges %s, échéance %s)', id, rent, charges, due_day), '; ')
  into v_invalid_tenants
  from (
    select id, rent, charges, due_day
    from public.tenants
    where rent is null or rent < 0
       or charges is null or charges < 0
       or due_day is not null and due_day not between 1 and 28
    order by id
    limit 20
  ) invalid;

  if v_invalid_tenants is not null then
    raise exception 'Montants ou jours d’échéance invalides dans tenants (aucune donnée modifiée) : %',
      v_invalid_tenants using errcode = '23514';
  end if;

  select string_agg(format('%s (montant %s)', id, amount), '; ')
  into v_invalid_payments
  from (
    select id, amount
    from public.payments
    where amount is null or amount <= 0
    order by id
    limit 20
  ) invalid;

  if v_invalid_payments is not null then
    raise exception 'Montants de paiement invalides (aucune donnée modifiée) : %',
      v_invalid_payments using errcode = '23514';
  end if;

  select string_agg(format('%s / %s', owner_id, receipt_no), '; ' order by owner_id, receipt_no)
  into v_large_receipts
  from (
    select owner_id, receipt_no
    from public.payments
    where receipt_no ~ '^R-[0-9]{4}-[0-9]+$'
      and substring(receipt_no from '^R-[0-9]{4}-([0-9]+)$')::numeric > 9223372036854775807
    order by owner_id, receipt_no
    limit 20
  ) too_large;

  if v_large_receipts is not null then
    raise exception 'Compteur de reçu supérieur à la limite prise en charge (aucune donnée modifiée) : %',
      v_large_receipts using errcode = '22003';
  end if;
end $$;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated, service_role;
grant usage on schema private to authenticated, supabase_auth_admin;

alter table public.tenants
  add column if not exists archived_at date,
  add column if not exists rent_effective_month date;

update public.tenants
set rent_effective_month = date_trunc('month', current_date)::date
where rent_effective_month is null;

update public.tenants
set due_day = 5
where due_day is null;

update public.tenants
set archived_at = current_date
where active is not true and archived_at is null;

alter table public.tenants
  alter column rent_effective_month set default date_trunc('month', current_date)::date,
  alter column rent_effective_month set not null,
  alter column rent set not null,
  alter column charges set not null,
  alter column due_day set default 5,
  alter column due_day set not null;

alter table public.payments
  add column if not exists cancelled_at timestamptz,
  add column if not exists cancel_reason text;

create table if not exists public.tenant_rent_history (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  owner_id uuid not null references public.profiles(id) on delete cascade,
  effective_month date not null check (extract(day from effective_month) = 1),
  rent numeric not null check (rent >= 0),
  charges numeric not null check (charges >= 0),
  currency text,
  created_at timestamptz not null default now(),
  constraint tenant_rent_history_tenant_month_key unique (tenant_id, effective_month)
);
create index if not exists rent_history_owner_tenant_effective_idx
  on public.tenant_rent_history (owner_id, tenant_id, effective_month, id);

create table if not exists private.receipt_counters (
  owner_id uuid not null references public.profiles(id) on delete cascade,
  receipt_year integer not null,
  last_number bigint not null check (last_number > 0),
  primary key (owner_id, receipt_year)
);
alter table private.receipt_counters enable row level security;
revoke all on table private.receipt_counters from public, anon, authenticated, service_role;

create or replace function private.next_receipt_no(p_owner_id uuid, p_paid_on date)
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

insert into private.receipt_counters(owner_id, receipt_year, last_number)
select
  owner_id,
  substring(receipt_no from '^R-([0-9]{4})-[0-9]+$')::integer,
  max(substring(receipt_no from '^R-[0-9]{4}-([0-9]+)$')::bigint)
from public.payments
where receipt_no ~ '^R-[0-9]{4}-[0-9]+$'
group by owner_id, substring(receipt_no from '^R-([0-9]{4})-[0-9]+$')::integer
on conflict (owner_id, receipt_year) do update
set last_number = greatest(private.receipt_counters.last_number, excluded.last_number);

do $$
declare
  payment_row record;
begin
  for payment_row in
    select id, owner_id, paid_on
    from public.payments
    where receipt_no is null or btrim(receipt_no) = ''
    order by created_at, id
  loop
    update public.payments
    set receipt_no = private.next_receipt_no(payment_row.owner_id, payment_row.paid_on)
    where id = payment_row.id;
  end loop;
end $$;

alter table public.payments alter column receipt_no set not null;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.payments'::regclass
      and conname = 'payments_owner_receipt_no_key'
  ) then
    alter table public.payments
      add constraint payments_owner_receipt_no_key unique (owner_id, receipt_no);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.payments'::regclass
      and conname = 'payments_amount_positive_check'
  ) then
    alter table public.payments
      add constraint payments_amount_positive_check check (amount > 0);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.payments'::regclass
      and conname = 'payments_cancellation_fields_check'
  ) then
    alter table public.payments
      add constraint payments_cancellation_fields_check check (
        (cancelled_at is null and cancel_reason is null)
        or (cancelled_at is not null and cancel_reason is not null and length(btrim(cancel_reason)) > 0)
      );
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.tenants'::regclass
      and conname = 'tenants_rent_nonnegative_check'
  ) then
    alter table public.tenants
      add constraint tenants_rent_nonnegative_check check (rent >= 0);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.tenants'::regclass
      and conname = 'tenants_charges_nonnegative_check'
  ) then
    alter table public.tenants
      add constraint tenants_charges_nonnegative_check check (charges >= 0);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.tenants'::regclass
      and conname = 'tenants_due_day_range_check'
  ) then
    alter table public.tenants
      add constraint tenants_due_day_range_check check (due_day between 1 and 28);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.tenants'::regclass
      and conname = 'tenants_deposit_nonnegative_check'
  ) then
    alter table public.tenants
      add constraint tenants_deposit_nonnegative_check check (deposit is null or deposit >= 0);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.tenants'::regclass
      and conname = 'tenants_rent_effective_month_first_day_check'
  ) then
    alter table public.tenants
      add constraint tenants_rent_effective_month_first_day_check
      check (extract(day from rent_effective_month) = 1);
  end if;
end $$;

create or replace function private.assign_payment_receipt_no()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.owner_id is null then new.owner_id := auth.uid(); end if;
  if new.paid_on is null then new.paid_on := current_date; end if;
  new.receipt_no := private.next_receipt_no(new.owner_id, new.paid_on);
  return new;
end $$;
revoke all on function private.assign_payment_receipt_no() from public, anon, authenticated, service_role;
drop trigger if exists payments_assign_receipt_no on public.payments;
create trigger payments_assign_receipt_no
before insert on public.payments
for each row execute function private.assign_payment_receipt_no();

create or replace function private.capture_tenant_rent_history()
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
drop trigger if exists tenants_capture_rent_history on public.tenants;
create trigger tenants_capture_rent_history
after insert or update of rent, charges, currency on public.tenants
for each row execute function private.capture_tenant_rent_history();

insert into public.tenant_rent_history
  (tenant_id, owner_id, effective_month, rent, charges, currency)
select
  id, owner_id, rent_effective_month, rent, charges, currency
from public.tenants
on conflict (tenant_id, effective_month) do nothing;

alter table public.tenant_rent_history enable row level security;
drop policy if exists rent_history_select on public.tenant_rent_history;
create policy rent_history_select on public.tenant_rent_history
  for select to authenticated
  using (owner_id = (select auth.uid()));
revoke all on table public.tenant_rent_history from public, anon, authenticated, service_role;
grant select on table public.tenant_rent_history to authenticated;

drop policy if exists y_insert on public.payments;
create policy y_insert on public.payments for insert to authenticated
  with check (owner_id = (select auth.uid())
              and (select private.is_subscribed())
              and cancelled_at is null
              and cancel_reason is null
              and exists (select 1 from public.tenants t
                          where t.id = payments.tenant_id and t.owner_id = (select auth.uid())));
revoke all on table public.payments from public, anon, authenticated;
grant select, insert on table public.payments to authenticated;

create or replace function public.cancel_payment(p_payment_id uuid, p_reason text)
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

create index if not exists tenants_owner_created_id_idx
  on public.tenants (owner_id, created_at, id);
create index if not exists payments_owner_created_id_idx
  on public.payments (owner_id, created_at, id);

commit;
