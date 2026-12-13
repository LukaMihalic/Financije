-- =====================================================================
--  FINANCIJE – postavljanje baze u Supabaseu  (verzija 21)
--  Pokreni CIJELU skriptu u: Supabase -> SQL Editor -> New query -> Run
--  Sigurno ju je pokrenuti više puta – ništa se ne briše i ne duplicira.
--  Usput napravi profil i kategorije za već registrirane korisnike.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- PROFILI ----------
create table if not exists public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default 'Ja',
  invite_code  text unique not null,
  partner_id   uuid references public.profiles(id) on delete set null,
  created_at   timestamptz not null default now()
);

-- stanje računa (v4)
alter table public.profiles add column if not exists opening_balance numeric(12,2);
alter table public.profiles add column if not exists opening_date    date;

-- ---------- RAČUNI (v9) ----------
create table if not exists public.accounts (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name            text not null,
  icon            text not null default '🏦',
  opening_balance numeric(12,2) not null default 0,
  opening_date    date not null default current_date,
  sort            int not null default 100,
  archived        boolean not null default false,
  created_at      timestamptz not null default now()
);

-- ---------- KATEGORIJE ----------
create table if not exists public.categories (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name       text not null,
  kind       text not null check (kind in ('expense','income')),
  icon       text not null default '📦',
  budget     numeric(12,2),
  sort       int not null default 100,
  created_at timestamptz not null default now()
);

-- ---------- PONAVLJAJUĆI UNOSI ----------
create table if not exists public.recurring (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null default auth.uid() references auth.users(id) on delete cascade,
  kind         text not null check (kind in ('expense','income')),
  amount       numeric(12,2) not null check (amount > 0),
  category_id  uuid references public.categories(id) on delete set null,
  note         text,
  day_of_month int not null check (day_of_month between 1 and 31),
  is_shared    boolean not null default false,
  last_month   text,
  active       boolean not null default true,
  created_at   timestamptz not null default now()
);

-- ---------- TRANSAKCIJE ----------
create table if not exists public.transactions (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null default auth.uid() references auth.users(id) on delete cascade,
  kind         text not null check (kind in ('expense','income','settlement')),
  amount       numeric(12,2) not null check (amount > 0),
  category_id  uuid references public.categories(id) on delete set null,
  date         date not null default current_date,
  note         text,
  is_shared    boolean not null default false,
  recurring_id uuid references public.recurring(id) on delete set null,
  created_at   timestamptz not null default now(),
  unique (recurring_id, date)
);
create index if not exists transactions_user_date on public.transactions (user_id, date);
alter table public.transactions add column if not exists account_id    uuid references public.accounts(id) on delete set null;
alter table public.transactions add column if not exists to_account_id uuid references public.accounts(id) on delete set null;
alter table public.recurring    add column if not exists account_id    uuid references public.accounts(id) on delete set null;
alter table public.transactions drop constraint if exists transactions_kind_check;
alter table public.transactions add constraint transactions_kind_check
  check (kind in ('expense','income','settlement','transfer'));

-- ---------- POMOĆNA FUNKCIJA: tko je moj partner ----------
create or replace function public.my_partner() returns uuid
language sql stable security definer set search_path = public as $$
  select partner_id from public.profiles where id = auth.uid()
$$;

-- ---------- PROFIL + OSNOVNE KATEGORIJE ZA KORISNIKA ----------
create or replace function public.seed_user(p_id uuid, p_email text, p_name text) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, display_name, invite_code)
  values (
    p_id,
    coalesce(nullif(trim(p_name), ''), split_part(p_email, '@', 1), 'Ja'),
    upper(substr(md5(random()::text || p_id::text), 1, 6))
  )
  on conflict (id) do nothing;

  if not exists (select 1 from public.accounts where user_id = p_id) then
    insert into public.accounts (user_id, name, icon, sort) values
      (p_id, 'Tekući račun', '🏦', 1),
      (p_id, 'Gotovina',     '💵', 2);
  end if;

  if not exists (select 1 from public.categories where user_id = p_id) then
    insert into public.categories (user_id, name, kind, icon, sort) values
      (p_id, 'Hrana i namirnice',  'expense', '🛒', 1),
      (p_id, 'Stanovanje',         'expense', '🏠', 2),
      (p_id, 'Režije',             'expense', '💡', 3),
      (p_id, 'Prijevoz',           'expense', '🚗', 4),
      (p_id, 'Kafići i restorani', 'expense', '☕', 5),
      (p_id, 'Izlasci i zabava',   'expense', '🎉', 6),
      (p_id, 'Zdravlje',           'expense', '💊', 7),
      (p_id, 'Odjeća',             'expense', '👕', 8),
      (p_id, 'Pretplate',          'expense', '📱', 9),
      (p_id, 'Ljubimci',           'expense', '🐾', 10),
      (p_id, 'Pokloni',            'expense', '🎁', 11),
      (p_id, 'Putovanja',          'expense', '✈️', 12),
      (p_id, 'Ostalo',             'expense', '📦', 13),
      (p_id, 'Plaća',              'income',  '💼', 1),
      (p_id, 'Dodatni posao',      'income',  '💶', 2),
      (p_id, 'Ostali prihodi',     'income',  '💰', 3);
  end if;
end $$;

revoke execute on function public.seed_user(uuid, text, text) from public, anon, authenticated;

-- Aplikacija ovo poziva ako prijavljenom korisniku nedostaje profil
create or replace function public.ensure_my_profile() returns void
language plpgsql security definer set search_path = public as $$
declare u auth.users;
begin
  select * into u from auth.users where id = auth.uid();
  if u.id is null then raise exception 'Nisi prijavljen.'; end if;
  perform public.seed_user(u.id, u.email, u.raw_user_meta_data->>'display_name');
end $$;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.seed_user(new.id, new.email, new.raw_user_meta_data->>'display_name');
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- POVEZIVANJE S PARTNEROM ----------
create or replace function public.link_partner(p_code text) returns text
language plpgsql security definer set search_path = public as $$
declare
  me    uuid := auth.uid();
  other uuid;
begin
  if me is null then raise exception 'Nisi prijavljen.'; end if;
  select id into other from profiles where invite_code = upper(trim(p_code));
  if other is null then raise exception 'Taj kod ne postoji.'; end if;
  if other = me then raise exception 'To je tvoj vlastiti kod.'; end if;
  if exists (select 1 from profiles where id in (me, other) and partner_id is not null) then
    raise exception 'Jedan od vas je već povezan s nekim.';
  end if;
  update profiles set partner_id = other where id = me;
  update profiles set partner_id = me    where id = other;
  return (select display_name from profiles where id = other);
end $$;

create or replace function public.unlink_partner() returns void
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  other uuid;
begin
  select partner_id into other from profiles where id = me;
  update profiles set partner_id = null where id = me;
  if other is not null then
    update profiles set partner_id = null where id = other and partner_id = me;
  end if;
end $$;

-- ---------- SIGURNOST (Row Level Security) ----------
alter table public.profiles     enable row level security;
alter table public.categories   enable row level security;
alter table public.recurring    enable row level security;
alter table public.transactions enable row level security;

drop policy if exists profiles_select on public.profiles;
drop policy if exists profiles_update on public.profiles;
create policy profiles_select on public.profiles for select
  using (id = auth.uid() or id = public.my_partner());
create policy profiles_update on public.profiles for update
  using (id = auth.uid()) with check (id = auth.uid());
revoke update on public.profiles from anon, authenticated;
grant  update (display_name, opening_balance, opening_date) on public.profiles to authenticated;

drop policy if exists categories_select on public.categories;
drop policy if exists categories_insert on public.categories;
drop policy if exists categories_update on public.categories;
drop policy if exists categories_delete on public.categories;
create policy categories_select on public.categories for select
  using (user_id = auth.uid() or user_id = public.my_partner());
create policy categories_insert on public.categories for insert
  with check (user_id = auth.uid());
create policy categories_update on public.categories for update
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy categories_delete on public.categories for delete
  using (user_id = auth.uid());

alter table public.accounts enable row level security;
drop policy if exists accounts_all on public.accounts;
create policy accounts_all on public.accounts for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists recurring_all on public.recurring;
create policy recurring_all on public.recurring for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists tx_select on public.transactions;
drop policy if exists tx_insert on public.transactions;
drop policy if exists tx_update on public.transactions;
drop policy if exists tx_delete on public.transactions;
create policy tx_select on public.transactions for select
  using (user_id = auth.uid() or (is_shared and user_id = public.my_partner()));
create policy tx_insert on public.transactions for insert
  with check (user_id = auth.uid());
create policy tx_update on public.transactions for update
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy tx_delete on public.transactions for delete
  using (user_id = auth.uid());

-- ---------- v10: uvoz, oznake, brzi unosi, ciljevi ----------

-- trgovac (iz izvoda), oznake i otisak uvezenog reda (za prepoznavanje duplikata)
alter table public.transactions add column if not exists merchant    text;
alter table public.transactions add column if not exists tags        text[];
alter table public.transactions add column if not exists import_hash text;
create index if not exists transactions_import_hash on public.transactions (user_id, import_hash);

-- naučena pravila: trgovac -> kategorija
create table if not exists public.cat_rules (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  pattern     text not null,
  category_id uuid not null references public.categories(id) on delete cascade,
  created_at  timestamptz not null default now(),
  unique (user_id, pattern)
);

-- brzi unosi (favoriti)
create table if not exists public.favorites (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  label       text not null,
  icon        text not null default '⭐',
  kind        text not null default 'expense' check (kind in ('expense','income')),
  amount      numeric(12,2) not null check (amount > 0),
  category_id uuid references public.categories(id) on delete set null,
  account_id  uuid references public.accounts(id) on delete set null,
  note        text,
  sort        int not null default 100,
  created_at  timestamptz not null default now()
);

-- ciljevi štednje
create table if not exists public.goals (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name        text not null,
  icon        text not null default '🎯',
  target      numeric(12,2) not null check (target > 0),
  saved       numeric(12,2) not null default 0,
  deadline    date,
  account_id  uuid references public.accounts(id) on delete set null,
  done        boolean not null default false,
  created_at  timestamptz not null default now()
);

alter table public.cat_rules enable row level security;
alter table public.favorites enable row level security;
alter table public.goals     enable row level security;
drop policy if exists cat_rules_all on public.cat_rules;
drop policy if exists favorites_all on public.favorites;
drop policy if exists goals_all     on public.goals;
create policy cat_rules_all on public.cat_rules for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy favorites_all on public.favorites for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy goals_all     on public.goals     for all using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---------- v11: zajednički račun ----------

alter table public.accounts add column if not exists shared boolean not null default false;

-- je li račun zajednički račun mene ili mog partnera
create or replace function public.is_joint_account(a uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select a is not null and exists (
    select 1 from public.accounts x
    where x.id = a and x.shared
      and x.user_id in (auth.uid(), (select partner_id from public.profiles where id = auth.uid())))
$$;

-- smijem li upisati unos na ovaj račun (svoj ili partnerov zajednički)
create or replace function public.can_use_account(a uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select a is null or exists (
    select 1 from public.accounts x
    where x.id = a and (x.user_id = auth.uid()
      or (x.shared and x.user_id = (select partner_id from public.profiles where id = auth.uid()))))
$$;

-- partner vidi moje zajedničke račune
drop policy if exists accounts_partner_select on public.accounts;
create policy accounts_partner_select on public.accounts for select to authenticated
  using (shared and user_id in (select p.partner_id from public.profiles p where p.id = auth.uid()));

-- partner smije mijenjati naziv i stanje zajedničkog računa (ne i vlasnika ni to da je zajednički)
drop policy if exists accounts_partner_update on public.accounts;
create policy accounts_partner_update on public.accounts for update to authenticated
  using (shared and user_id in (select p.partner_id from public.profiles p where p.id = auth.uid()))
  with check (shared and user_id in (select p.partner_id from public.profiles p where p.id = auth.uid()));
-- partner ne može preuzeti račun ni ukinuti mu zajedničko: vlasnik i "zajednički" ostaju kakvi jesu
create or replace function public.accounts_guard() returns trigger language plpgsql as $$
begin
  if auth.uid() is not null and old.user_id <> auth.uid() then
    new.user_id := old.user_id;
    new.shared := old.shared;
  end if;
  return new;
end $$;
drop trigger if exists accounts_guard on public.accounts;
create trigger accounts_guard before update on public.accounts for each row execute function public.accounts_guard();

-- unosi: partner vidi zajedničke troškove i sve unose na zajedničkim računima
drop policy if exists tx_select on public.transactions;
drop policy if exists tx_insert on public.transactions;
drop policy if exists tx_update on public.transactions;
create policy tx_select on public.transactions for select to authenticated
  using (user_id = auth.uid()
    or (user_id in (select p.partner_id from public.profiles p where p.id = auth.uid())
        and (is_shared or public.is_joint_account(account_id) or public.is_joint_account(to_account_id))));
create policy tx_insert on public.transactions for insert
  with check (user_id = auth.uid() and public.can_use_account(account_id) and public.can_use_account(to_account_id));
create policy tx_update on public.transactions for update
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and public.can_use_account(account_id) and public.can_use_account(to_account_id));

-- ---------- v12: stavke s računa (Claude) ----------

-- stavke pročitane s računa: [{ name, qty, price, category }]
alter table public.transactions add column if not exists items jsonb;

-- evidencija korištenja (za dnevno ograničenje u funkciji procitaj-racun)
create table if not exists public.ai_usage (
  id         bigint generated always as identity primary key,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.ai_usage add column if not exists kind text not null default 'racun';  -- racun / pitanje

-- v20.6: čiji je unos na zajedničkom računu (self = onoga tko je upisao, other = njegovog partnera, half/prazno = pola-pola)
alter table public.transactions add column if not exists joint_share text;
alter table public.transactions drop constraint if exists transactions_joint_share_check;
alter table public.transactions add constraint transactions_joint_share_check check (joint_share in ('self','other','half'));
notify pgrst, 'reload schema';
alter table public.ai_usage enable row level security;
drop policy if exists ai_usage_all on public.ai_usage;
create policy ai_usage_all on public.ai_usage for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---------- PROFILI ZA VEĆ REGISTRIRANE KORISNIKE ----------
select public.seed_user(u.id, u.email, u.raw_user_meta_data->>'display_name')
from auth.users u;

-- =====================================================================
--  v21: PRIJATELJI I SPLIT RAČUNI (npr. putovanja)
--  Prijatelji imaju svoj račun u aplikaciji; povezujete se kodom (isti kod kao za partnera).
--  Trošak u split računu svakom članu upisuje njegov dio kao običan unos (za statistiku),
--  a onome tko je platio skida cijeli iznos sa stanja računa.
-- =====================================================================

-- ---------- prijatelji ----------
create table if not exists public.friendships (
  user_id    uuid not null references auth.users(id) on delete cascade,
  friend_id  uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, friend_id),
  check (user_id <> friend_id)
);
alter table public.friendships enable row level security;
drop policy if exists friendships_select on public.friendships;
create policy friendships_select on public.friendships for select to authenticated using (user_id = auth.uid());

-- ---------- split računi ----------
create table if not exists public.split_groups (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  icon       text not null default '✈️',
  created_by uuid not null default auth.uid() references auth.users(id) on delete cascade,
  closed     boolean not null default false,
  created_at timestamptz not null default now()
);
create table if not exists public.split_members (
  group_id uuid not null references public.split_groups(id) on delete cascade,
  user_id  uuid not null references auth.users(id) on delete cascade,
  added_at timestamptz not null default now(),
  primary key (group_id, user_id)
);
create table if not exists public.split_expenses (
  id            uuid primary key default gen_random_uuid(),
  group_id      uuid not null references public.split_groups(id) on delete cascade,
  kind          text not null default 'expense' check (kind in ('expense','settle')),
  title         text,
  amount        numeric(12,2) not null check (amount > 0),
  date          date not null default current_date,
  paid_by       uuid not null references auth.users(id) on delete cascade,
  to_user       uuid references auth.users(id) on delete cascade,              -- podmirenje: kome je plaćeno
  shares        jsonb not null default '{}'::jsonb,                            -- trošak: { user_id: iznos }
  category_id   uuid references public.categories(id) on delete set null,     -- kategorija onoga tko je upisao
  account_id    uuid references public.accounts(id) on delete set null,       -- račun s kojeg je platio
  to_account_id uuid references public.accounts(id) on delete set null,       -- podmirenje: račun na koji je primio
  created_by    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at    timestamptz not null default now()
);
create index if not exists split_expenses_group on public.split_expenses (group_id, date);
create index if not exists split_members_user on public.split_members (user_id);

-- unosi nastali iz split računa: amount = moj dio (za statistiku), split_paid = koliko je otišlo s mog računa
alter table public.transactions add column if not exists split_id   uuid references public.split_expenses(id) on delete cascade;
alter table public.transactions add column if not exists split_paid numeric(12,2);
create index if not exists transactions_split on public.transactions (split_id);
alter table public.transactions drop constraint if exists transactions_amount_check;
alter table public.transactions add constraint transactions_amount_check check (amount > 0 or (split_id is not null and amount >= 0));

-- ---------- pomoćne funkcije ----------
create or replace function public.is_split_member(g uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.split_members where group_id = g and user_id = auth.uid())
$$;

-- ja, moj partner ili moj prijatelj
create or replace function public.is_my_friend(u uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select u = auth.uid()
    or u = (select partner_id from public.profiles where id = auth.uid())
    or exists (select 1 from public.friendships where user_id = auth.uid() and friend_id = u)
$$;

-- ---------- RLS ----------
alter table public.split_groups   enable row level security;
alter table public.split_members  enable row level security;
alter table public.split_expenses enable row level security;

drop policy if exists split_groups_select on public.split_groups;
drop policy if exists split_groups_update on public.split_groups;
drop policy if exists split_groups_delete on public.split_groups;
create policy split_groups_select on public.split_groups for select to authenticated using (public.is_split_member(id));
create policy split_groups_update on public.split_groups for update to authenticated
  using (created_by = auth.uid()) with check (created_by = auth.uid());
create policy split_groups_delete on public.split_groups for delete to authenticated using (created_by = auth.uid());

drop policy if exists split_members_select on public.split_members;
create policy split_members_select on public.split_members for select to authenticated using (public.is_split_member(group_id));

drop policy if exists split_expenses_select on public.split_expenses;
drop policy if exists split_expenses_insert on public.split_expenses;
drop policy if exists split_expenses_update on public.split_expenses;
drop policy if exists split_expenses_delete on public.split_expenses;
create policy split_expenses_select on public.split_expenses for select to authenticated using (public.is_split_member(group_id));
create policy split_expenses_insert on public.split_expenses for insert to authenticated with check (public.is_split_member(group_id));
create policy split_expenses_update on public.split_expenses for update to authenticated
  using (public.is_split_member(group_id)) with check (public.is_split_member(group_id));
create policy split_expenses_delete on public.split_expenses for delete to authenticated using (public.is_split_member(group_id));

-- ---------- prijatelji: dodavanje kodom, popis imena ----------
create or replace function public.add_friend(p_code text) returns text
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); other uuid;
begin
  if me is null then raise exception 'Nisi prijavljen.'; end if;
  select id into other from profiles where invite_code = upper(trim(p_code));
  if other is null then raise exception 'Taj kod ne postoji.'; end if;
  if other = me then raise exception 'To je tvoj vlastiti kod.'; end if;
  insert into friendships (user_id, friend_id) values (me, other), (other, me) on conflict do nothing;
  return (select display_name from profiles where id = other);
end $$;

create or replace function public.remove_friend(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from friendships where (user_id = auth.uid() and friend_id = p_id) or (user_id = p_id and friend_id = auth.uid());
end $$;

-- imena ljudi koje smijem vidjeti: ja, partner, prijatelji i članovi mojih split računa
create or replace function public.split_people() returns table (id uuid, display_name text, rel text)
language sql stable security definer set search_path = public as $$
  select p.id, p.display_name,
    case when p.id = auth.uid() then 'ja'
         when p.id = (select partner_id from profiles where id = auth.uid()) then 'partner'
         when exists (select 1 from friendships f where f.user_id = auth.uid() and f.friend_id = p.id) then 'prijatelj'
         else 'clan' end
  from profiles p
  where auth.uid() is not null and (
        p.id = auth.uid()
     or p.id = (select partner_id from profiles where id = auth.uid())
     or p.id in (select friend_id from friendships where user_id = auth.uid())
     or p.id in (select m2.user_id from split_members m1 join split_members m2 on m2.group_id = m1.group_id where m1.user_id = auth.uid()))
$$;

-- ---------- split računi: nova grupa, članovi ----------
create or replace function public.split_create(p_name text, p_icon text, p_members uuid[]) returns uuid
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); g uuid; m uuid;
begin
  if me is null then raise exception 'Nisi prijavljen.'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'Upiši naziv.'; end if;
  insert into split_groups (name, icon, created_by) values (trim(p_name), coalesce(nullif(trim(p_icon), ''), '✈️'), me) returning id into g;
  insert into split_members (group_id, user_id) values (g, me);
  foreach m in array coalesce(p_members, '{}'::uuid[]) loop
    if not public.is_my_friend(m) then raise exception 'U split račun možeš dodati samo prijatelje i partnera.'; end if;
    insert into split_members (group_id, user_id) values (g, m) on conflict do nothing;
  end loop;
  return g;
end $$;

create or replace function public.split_add_member(p_group uuid, p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_split_member(p_group) then raise exception 'Nisi član ovog split računa.'; end if;
  if not public.is_my_friend(p_user) then raise exception 'U split račun možeš dodati samo prijatelje i partnera.'; end if;
  insert into split_members (group_id, user_id) values (p_group, p_user) on conflict do nothing;
end $$;

create or replace function public.split_remove_member(p_group uuid, p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from split_groups where id = p_group and created_by = auth.uid()) then
    raise exception 'Članove može uklanjati samo onaj tko je napravio split račun.'; end if;
  if p_user = auth.uid() then raise exception 'Ne možeš ukloniti sebe.'; end if;
  if exists (select 1 from split_expenses where group_id = p_group
             and (paid_by = p_user or to_user = p_user or coalesce((shares->>p_user::text)::numeric, 0) > 0)) then
    raise exception 'Ima troškove u ovom split računu – ne može se ukloniti.'; end if;
  delete from split_members where group_id = p_group and user_id = p_user;
end $$;

-- ---------- provjera troška prije spremanja ----------
create or replace function public.split_check() returns trigger
language plpgsql security definer set search_path = public as $$
declare s numeric := 0; n int := 0; r record;
begin
  if tg_op = 'INSERT' then new.created_by := coalesce(auth.uid(), new.created_by);
  else new.created_by := old.created_by; new.group_id := old.group_id; end if;
  if (select closed from split_groups where id = new.group_id) then raise exception 'Split račun je zatvoren – prvo ga ponovno otvori.'; end if;
  if not exists (select 1 from split_members where group_id = new.group_id and user_id = new.paid_by) then
    raise exception 'Onaj tko je platio nije član split računa.'; end if;
  if new.account_id is not null and not exists (select 1 from accounts where id = new.account_id and user_id = new.paid_by and not shared) then
    new.account_id := null; end if;
  if new.kind = 'settle' then
    if new.to_user is null or new.to_user = new.paid_by
       or not exists (select 1 from split_members where group_id = new.group_id and user_id = new.to_user) then
      raise exception 'Odaberi kome je plaćeno.'; end if;
    if new.to_account_id is not null and not exists (select 1 from accounts where id = new.to_account_id and user_id = new.to_user and not shared) then
      new.to_account_id := null; end if;
    new.shares := '{}'::jsonb; new.category_id := null;
  else
    new.to_user := null; new.to_account_id := null;
    for r in select key, value from jsonb_each_text(new.shares) loop
      if r.value::numeric < 0 then raise exception 'Dio ne može biti negativan.'; end if;
      if not exists (select 1 from split_members where group_id = new.group_id and user_id = r.key::uuid) then
        raise exception 'Netko u podjeli nije član split računa.'; end if;
      s := s + r.value::numeric; if r.value::numeric > 0 then n := n + 1; end if;
    end loop;
    if n = 0 or abs(s - new.amount) > 0.01 then raise exception 'Dijelovi se ne zbrajaju u ukupan iznos.'; end if;
  end if;
  return new;
end $$;
drop trigger if exists split_check on public.split_expenses;
create trigger split_check before insert or update on public.split_expenses for each row execute function public.split_check();

-- ---------- svakom članu upiši njegov dio kao unos ----------
create or replace function public.split_sync() returns trigger
language plpgsql security definer set search_path = public as $$
declare e public.split_expenses; g public.split_groups; m uuid; sh numeric; paid numeric; cat uuid; cname text; nm text;
begin
  if tg_op = 'UPDATE' then delete from transactions where split_id = old.id; end if;
  e := new;
  select * into g from split_groups where id = e.group_id;
  nm := g.icon || ' ' || g.name || coalesce(' · ' || nullif(trim(e.title), ''), '');
  if e.kind = 'settle' then
    insert into transactions (user_id, kind, amount, date, note, account_id, split_id, split_paid) values
      (e.paid_by, 'settlement', e.amount, e.date, nm, e.account_id,    e.id,  e.amount),
      (e.to_user, 'settlement', e.amount, e.date, nm, e.to_account_id, e.id, -e.amount);
    return new;
  end if;
  select name into cname from categories where id = e.category_id;
  for m in select distinct x from (select k::uuid as x from jsonb_object_keys(e.shares) k union select e.paid_by) s loop
    sh := coalesce((e.shares->>m::text)::numeric, 0);
    paid := case when m = e.paid_by then e.amount else 0 end;
    continue when sh = 0 and paid = 0;
    cat := null;
    if cname is not null then
      select id into cat from categories where user_id = m and kind = 'expense' and lower(name) = lower(cname) order by sort limit 1;
    end if;
    insert into transactions (user_id, kind, amount, category_id, date, note, account_id, split_id, split_paid)
    values (m, 'expense', sh, cat, e.date, nm, case when m = e.paid_by then e.account_id end, e.id, paid);
  end loop;
  return new;
end $$;
drop trigger if exists split_sync on public.split_expenses;
create trigger split_sync after insert or update on public.split_expenses for each row execute function public.split_sync();

notify pgrst, 'reload schema';
