-- Update 03: Ämter mit mehreren Personen, gewählte Vereinsämter, News-Bereich
-- Einmal komplett im Supabase "SQL Editor" ausführen (NACH schema.sql und 02_wer_macht_was.sql).
-- Ändert nichts an den Codes, an den Trainingseinträgen oder an den Aufgaben.
-- Bisherige Amtsinhaberinnen werden übernommen. Danach die neue index.html hochladen.

-- ---------- Ämter: gewählte Vereinsämter ----------
alter table public.wt_roles add column if not exists elected boolean not null default false;

-- ---------- Ämter: mehrere Personen pro Amt ----------
create table if not exists public.wt_role_holders (
  role_id uuid not null references public.wt_roles (id) on delete cascade,
  holder  text not null check (char_length(holder) between 1 and 80),
  since   date not null default current_date,
  until   date,
  primary key (role_id, holder)
);
alter table public.wt_role_holders enable row level security;
revoke all on public.wt_role_holders from anon, authenticated;

-- Bisherige Inhaberinnen in die neue Tabelle übernehmen (der Verlauf bleibt, wie er ist)
insert into public.wt_role_holders (role_id, holder, since, until)
  select id, holder, coalesce(since, current_date), until from public.wt_roles where holder is not null
  on conflict do nothing;
update public.wt_roles set holder = null, since = null, until = null where holder is not null;

-- Bootsbauerin und Zeugwartinnen als gewählte Ämter markieren
update public.wt_roles set title = 'Zeugwartinnen', description = 'Verwalten Material, Skulls und Zubehör.'
  where title = 'Zeugwartin' and not exists (select 1 from public.wt_roles where title = 'Zeugwartinnen');
insert into public.wt_roles (title, description, elected) values
  ('Bootsbauerin',  'Kümmert sich um Pflege und kleine Reparaturen der Boote.', true),
  ('Zeugwartinnen', 'Verwalten Material, Skulls und Zubehör.', true)
on conflict (title) do update set elected = true;

-- Alte Ein-Personen-Funktionen werden nicht mehr gebraucht
drop function if exists public.wt_role_take(text, uuid, text, date);
drop function if exists public.wt_role_until(text, uuid, date);
drop function if exists public.wt_role_release(text, uuid);
drop function if exists public.wt_role_save(text, uuid, text, text);

-- Alles auf einmal laden: Aufgaben, Ämter (mit Personen und Verlauf), angemeldete Namen
create or replace function public.wt_board(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.wt_require(p_code, 'team');
  return jsonb_build_object(
    'tasks', coalesce((select jsonb_agg(to_jsonb(t) order by t.created_at) from public.wt_tasks t), '[]'::jsonb),
    'roles', coalesce((select jsonb_agg(jsonb_build_object(
        'id', r.id, 'title', r.title, 'description', r.description, 'elected', r.elected, 'created_at', r.created_at,
        'holders', coalesce((select jsonb_agg(jsonb_build_object('holder', h.holder, 'since', h.since, 'until', h.until) order by h.since, h.holder)
                             from public.wt_role_holders h where h.role_id = r.id), '[]'::jsonb),
        'history', coalesce((select jsonb_agg(to_jsonb(x) order by x.to_date desc, x.from_date desc)
                             from public.wt_role_history x where x.role_id = r.id and x.to_date is not null), '[]'::jsonb))
      order by r.title) from public.wt_roles r), '[]'::jsonb),
    'names', coalesce((select jsonb_agg(name order by name) from public.wt_rowers), '[]'::jsonb)
  );
end $$;

-- Amt anlegen oder ändern. "Gewählt" kann nur die Trainerin setzen; gewählte Ämter ändert nur sie.
create or replace function public.wt_role_save(p_code text, p_id uuid, p_title text, p_description text, p_elected boolean)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_coach boolean;
begin
  perform public.wt_require(p_code, 'team');
  v_coach := public.wt_role(p_code) = 'coach';
  if p_id is null then
    insert into public.wt_roles (title, description, elected)
      values (trim(p_title), coalesce(p_description, ''), v_coach and coalesce(p_elected, false))
      returning id into v_id;
  else
    if not v_coach and exists (select 1 from public.wt_roles where id = p_id and elected) then
      raise exception 'elected_role';
    end if;
    update public.wt_roles set title = trim(p_title), description = coalesce(p_description, ''),
      elected = case when v_coach then coalesce(p_elected, elected) else elected end
      where id = p_id returning id into v_id;
  end if;
  return v_id;
end $$;

create or replace function public.wt_role_delete(p_code text, p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.wt_require(p_code, 'team');
  if public.wt_role(p_code) <> 'coach' and exists (select 1 from public.wt_roles where id = p_id and elected) then
    raise exception 'elected_role';
  end if;
  delete from public.wt_roles where id = p_id;
end $$;

-- Person in ein Amt eintragen bzw. ihre Amtszeit ändern. Gewählte Ämter: nur mit Trainerinnen-Code.
create or replace function public.wt_role_join(p_code text, p_id uuid, p_name text, p_until date)
returns void language plpgsql security definer set search_path = public as $$
declare v_elected boolean; v_name text := trim(p_name);
begin
  perform public.wt_require(p_code, 'team');
  select elected into v_elected from public.wt_roles where id = p_id;
  if v_elected is null then raise exception 'not_found'; end if;
  if v_elected and public.wt_role(p_code) <> 'coach' then raise exception 'elected_role'; end if;
  if v_name is null or v_name = '' then raise exception 'name_missing'; end if;
  insert into public.wt_role_holders (role_id, holder, until) values (p_id, v_name, p_until)
    on conflict (role_id, holder) do update set until = excluded.until;
  if not exists (select 1 from public.wt_role_history where role_id = p_id and holder = v_name and to_date is null) then
    insert into public.wt_role_history (role_id, holder, from_date) values (p_id, v_name, current_date);
  end if;
end $$;

-- Person aus einem Amt austragen (Amt abgeben)
create or replace function public.wt_role_leave(p_code text, p_id uuid, p_name text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.wt_require(p_code, 'team');
  if public.wt_role(p_code) <> 'coach' and exists (select 1 from public.wt_roles where id = p_id and elected) then
    raise exception 'elected_role';
  end if;
  delete from public.wt_role_holders where role_id = p_id and holder = p_name;
  update public.wt_role_history set to_date = current_date where role_id = p_id and holder = p_name and to_date is null;
end $$;

-- Namensänderung auch in Aufgaben, Ämtern und News übernehmen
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
  end if;
end $$;

-- ---------- News: Termine und wichtige Hinweise ----------
create table if not exists public.wt_news (
  id         uuid primary key default gen_random_uuid(),
  kind       text not null check (kind in ('termin', 'hinweis')),
  title      text not null check (char_length(title) between 1 and 120),
  body       text not null default '' check (char_length(body) <= 2000),
  event_date date,
  event_time text check (event_time is null or event_time ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'),
  author     text,
  created_at timestamptz not null default now(),
  check (kind <> 'termin' or event_date is not null)
);
alter table public.wt_news enable row level security;
revoke all on public.wt_news from anon, authenticated;

create or replace function public.wt_news(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.wt_require(p_code, 'team');
  return coalesce((select jsonb_agg(to_jsonb(n) order by n.created_at desc) from public.wt_news n), '[]'::jsonb);
end $$;

-- Eintrag anlegen oder ändern (p_id = null legt neu an); liefert die id
create or replace function public.wt_news_save(p_code text, p_id uuid, p_kind text, p_title text, p_body text,
  p_date date, p_time text, p_author text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform public.wt_require(p_code, 'team');
  if p_id is null then
    insert into public.wt_news (kind, title, body, event_date, event_time, author)
      values (p_kind, trim(p_title), coalesce(p_body, ''),
              case when p_kind = 'termin' then p_date end, case when p_kind = 'termin' then nullif(p_time, '') end, p_author)
      returning id into v_id;
  else
    update public.wt_news set kind = p_kind, title = trim(p_title), body = coalesce(p_body, ''),
      event_date = case when p_kind = 'termin' then p_date end,
      event_time = case when p_kind = 'termin' then nullif(p_time, '') end
      where id = p_id returning id into v_id;
  end if;
  return v_id;
end $$;

create or replace function public.wt_news_delete(p_code text, p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.wt_require(p_code, 'team');
  delete from public.wt_news where id = p_id;
end $$;

grant execute on function public.wt_board(text),
  public.wt_role_save(text, uuid, text, text, boolean), public.wt_role_delete(text, uuid),
  public.wt_role_join(text, uuid, text, date), public.wt_role_leave(text, uuid, text),
  public.wt_profile(text, text, text, int),
  public.wt_news(text), public.wt_news_save(text, uuid, text, text, text, date, text, text),
  public.wt_news_delete(text, uuid) to anon, authenticated;
