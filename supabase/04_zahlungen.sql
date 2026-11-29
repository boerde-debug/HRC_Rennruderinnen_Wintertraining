-- News-Erweiterung: Zahlungen zum Abhaken (z. B. Jahresbeitrag Mannschaftskasse)
-- Anonym: gespeichert wird nur, DASS jemand eingezahlt hat – nie, welchen Betrag.
-- Einmal komplett im Supabase "SQL Editor" ausführen (NACH 03_aemter_news.sql).
-- Ändert nichts an bestehenden Einträgen. Kann gefahrlos erneut ausgeführt werden.

-- Neue Art 'zahlung' mit Betrag; event_date dient bei Zahlungen als "fällig bis"
alter table public.wt_news add column if not exists amount numeric(8,2) check (amount is null or amount >= 0);
alter table public.wt_news add column if not exists amounts numeric(8,2)[];  -- wählbare Beträge, z. B. {30,50,80}
alter table public.wt_news drop constraint if exists wt_news_kind_check;
alter table public.wt_news add constraint wt_news_kind_check check (kind in ('termin', 'hinweis', 'zahlung'));

-- Wer hat eingezahlt?
create table if not exists public.wt_news_checks (
  news_id    uuid not null references public.wt_news (id) on delete cascade,
  name       text not null check (char_length(name) between 1 and 80),
  checked_at timestamptz not null default now(),
  primary key (news_id, name)
);
alter table public.wt_news_checks enable row level security;
revoke all on public.wt_news_checks from anon, authenticated;

-- News laden – jetzt mit Liste, wer abgehakt hat
create or replace function public.wt_news(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.wt_require(p_code, 'team');
  return coalesce((select jsonb_agg(to_jsonb(n) || jsonb_build_object('checks',
      coalesce((select jsonb_agg(jsonb_build_object('name', c.name, 'checked_at', c.checked_at) order by c.name)
                from public.wt_news_checks c where c.news_id = n.id), '[]'::jsonb))
    order by n.created_at desc) from public.wt_news n), '[]'::jsonb);
end $$;

-- Eintrag anlegen oder ändern, mit Betrag (die alte Fassung ohne Betrag bleibt für ältere App-Versionen bestehen)
create or replace function public.wt_news_save(p_code text, p_id uuid, p_kind text, p_title text, p_body text,
  p_date date, p_time text, p_author text, p_amount numeric)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform public.wt_require(p_code, 'team');
  if p_id is null then
    insert into public.wt_news (kind, title, body, event_date, event_time, author, amount)
      values (p_kind, trim(p_title), coalesce(p_body, ''),
              case when p_kind in ('termin', 'zahlung') then p_date end,
              case when p_kind = 'termin' then nullif(p_time, '') end, p_author,
              case when p_kind = 'zahlung' then p_amount end)
      returning id into v_id;
  else
    update public.wt_news set kind = p_kind, title = trim(p_title), body = coalesce(p_body, ''),
      event_date = case when p_kind in ('termin', 'zahlung') then p_date end,
      event_time = case when p_kind = 'termin' then nullif(p_time, '') end,
      amount     = case when p_kind = 'zahlung' then p_amount end
      where id = p_id returning id into v_id;
  end if;
  return v_id;
end $$;

-- Eintrag anlegen oder ändern, mit mehreren wählbaren Beträgen
create or replace function public.wt_news_save(p_code text, p_id uuid, p_kind text, p_title text, p_body text,
  p_date date, p_time text, p_author text, p_amounts numeric[])
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_amounts numeric(8,2)[];
begin
  perform public.wt_require(p_code, 'team');
  if p_kind = 'zahlung' then
    select array_agg(a order by a) into v_amounts from (select distinct a from unnest(p_amounts) a where a is not null) x;
    if exists (select 1 from unnest(v_amounts) a where a < 0) or coalesce(array_length(v_amounts, 1), 0) > 10 then
      raise exception 'bad_amounts';
    end if;
  end if;
  if p_id is null then
    insert into public.wt_news (kind, title, body, event_date, event_time, author, amounts)
      values (p_kind, trim(p_title), coalesce(p_body, ''),
              case when p_kind in ('termin', 'zahlung') then p_date end,
              case when p_kind = 'termin' then nullif(p_time, '') end, p_author, v_amounts)
      returning id into v_id;
  else
    update public.wt_news set kind = p_kind, title = trim(p_title), body = coalesce(p_body, ''),
      event_date = case when p_kind in ('termin', 'zahlung') then p_date end,
      event_time = case when p_kind = 'termin' then nullif(p_time, '') end,
      amounts    = v_amounts, amount = null
      where id = p_id returning id into v_id;
  end if;
  return v_id;
end $$;

-- ---------- Bankverbindung der Mannschaftskasse (genau eine Zeile) ----------
create table if not exists public.wt_bank (
  id         int primary key default 1 check (id = 1),
  holder     text not null default '' check (char_length(holder) <= 100),
  iban       text not null default '' check (iban = '' or iban ~ '^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}$'),
  bic        text not null default '' check (char_length(bic) <= 11),
  bank       text not null default '' check (char_length(bank) <= 100),
  updated_by text,
  updated_at timestamptz
);
alter table public.wt_bank enable row level security;
revoke all on public.wt_bank from anon, authenticated;

create or replace function public.wt_bank(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.wt_require(p_code, 'team');
  return (select to_jsonb(b) - 'id' from public.wt_bank b where id = 1);
end $$;

-- Ändern dürfen nur die Trainerin oder wer gerade das Amt der Kassenwartin hat
create or replace function public.wt_bank_save(p_code text, p_holder text, p_iban text, p_bic text, p_bank text, p_actor text)
returns void language plpgsql security definer set search_path = public as $$
declare v_iban text := upper(regexp_replace(coalesce(p_iban, ''), '\s', '', 'g'));
begin
  perform public.wt_require(p_code, 'team');
  if public.wt_role(p_code) <> 'coach' and not exists (
      select 1 from public.wt_role_holders h join public.wt_roles r on r.id = h.role_id
      where r.title ilike '%kasse%' and h.holder = trim(p_actor)) then
    raise exception 'not_allowed';
  end if;
  insert into public.wt_bank (id, holder, iban, bic, bank, updated_by, updated_at)
    values (1, trim(coalesce(p_holder, '')), v_iban, upper(trim(coalesce(p_bic, ''))), trim(coalesce(p_bank, '')),
            case when public.wt_role(p_code) = 'coach' then 'Trainerin' else trim(p_actor) end, now())
    on conflict (id) do update set holder = excluded.holder, iban = excluded.iban, bic = excluded.bic,
      bank = excluded.bank, updated_by = excluded.updated_by, updated_at = excluded.updated_at;
end $$;

-- Abhaken bzw. Haken entfernen (anonym: nur Name + Zeitpunkt, kein Betrag)
create or replace function public.wt_news_check(p_code text, p_id uuid, p_name text, p_done boolean)
returns void language plpgsql security definer set search_path = public as $$
declare v_name text := trim(p_name);
begin
  perform public.wt_require(p_code, 'team');
  if v_name is null or v_name = '' then raise exception 'name_missing'; end if;
  if not exists (select 1 from public.wt_news where id = p_id and kind = 'zahlung') then raise exception 'not_found'; end if;
  if p_done then
    insert into public.wt_news_checks (news_id, name) values (p_id, v_name) on conflict do nothing;
  else
    delete from public.wt_news_checks where news_id = p_id and name = v_name;
  end if;
end $$;

-- Namensänderung auch bei den Haken übernehmen
create or replace function public.wt_profile(p_code text, p_old text, p_name text, p_grp int)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.wt_require(p_code, 'team');
  if p_old is null or p_old = p_name then
    insert into public.wt_rowers (name, grp) values (trim(p_name), p_grp)
      on conflict (name) do update set grp = excluded.grp;
  else
    update public.wt_rowers set name = trim(p_name), grp = p_grp where name = p_old;
    if not found then
      insert into public.wt_rowers (name, grp) values (trim(p_name), p_grp);
    end if;
    update public.wt_tasks set assignees = array_replace(assignees, p_old, trim(p_name)) where p_old = any(assignees);
    delete from public.wt_role_holders h where h.holder = p_old
      and exists (select 1 from public.wt_role_holders h2 where h2.role_id = h.role_id and h2.holder = trim(p_name));
    update public.wt_role_holders set holder = trim(p_name) where holder = p_old;
    update public.wt_role_history set holder = trim(p_name) where holder = p_old;
    update public.wt_news set author = trim(p_name) where author = p_old;
    delete from public.wt_news_checks c where c.name = p_old
      and exists (select 1 from public.wt_news_checks c2 where c2.news_id = c.news_id and c2.name = trim(p_name));
    update public.wt_news_checks set name = trim(p_name) where name = p_old;
  end if;
end $$;

grant execute on function public.wt_news(text),
  public.wt_news_save(text, uuid, text, text, text, date, text, text, numeric),
  public.wt_news_save(text, uuid, text, text, text, date, text, text, numeric[]),
  public.wt_bank(text), public.wt_bank_save(text, text, text, text, text, text),
  public.wt_news_check(text, uuid, text, boolean),
  public.wt_profile(text, text, text, int) to anon, authenticated;
