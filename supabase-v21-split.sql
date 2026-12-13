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
