-- =====================================================================
-- CNC video lesson: Tool Nose Radius Compensation — Supabase setup
-- Run ONCE in: Supabase Dashboard → (Nikasha project) → SQL Editor → New query → paste → Run
-- Safe to re-run. Creates only cnc_* objects; touches nothing else.
-- The questions and answer key are NOT in this public file. After this file, paste and run your
-- private supabase/answers.sql (see answers.sql.example; answers.sql is git-ignored).
-- Students start a lesson with their USN + a PIN that you issue from the dashboard (Roster & PINs).
-- =====================================================================
begin;
-- TNRC video lesson: tracking + grading backend (all objects prefixed cnc_)
-- Students never touch tables directly: they call SECURITY DEFINER RPCs with an attempt token.
-- Instructors (emails in cnc_instructors) read everything through RLS after Supabase Auth login.

create extension if not exists pgcrypto;

create table if not exists public.cnc_modules (
  id text primary key,
  title text not null,
  duration_s numeric not null,
  is_open boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.cnc_questions (
  module_id text not null references public.cnc_modules(id) on delete cascade,
  qid text not null,
  ord int not null,
  scene text,
  prompt text not null,
  options jsonb not null,          -- [{id,text}]  (public)
  answer text not null,            -- correct option id (never sent before answering)
  feedback jsonb not null,         -- {option_id: why-wrong text}
  why text not null,               -- explanation of the correct answer
  primary key (module_id, qid)
);

create table if not exists public.cnc_attempts (
  id uuid primary key default gen_random_uuid(),
  module_id text not null references public.cnc_modules(id) on delete cascade,
  usn text not null,
  name text not null,
  token uuid not null default gen_random_uuid(),
  attempt_no int not null default 1,
  started_at timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  completed_at timestamptz,
  watched_s numeric not null default 0,
  max_pos_s numeric not null default 0,
  segments jsonb not null default '[]'::jsonb,   -- merged [[a,b],...] seconds actually watched
  active_s numeric not null default 0,           -- wall-clock seconds with the page visible
  score int not null default 0,
  answered int not null default 0,
  total int not null default 0,
  seek_blocked int not null default 0,
  tab_hidden int not null default 0,
  rewinds int not null default 0,
  user_agent text
);
create index if not exists cnc_attempts_mod_usn on public.cnc_attempts(module_id, usn);

create table if not exists public.cnc_responses (
  attempt_id uuid not null references public.cnc_attempts(id) on delete cascade,
  qid text not null,
  chosen text not null,
  correct boolean not null,
  time_ms int,
  video_pos numeric,
  answered_at timestamptz not null default now(),
  primary key (attempt_id, qid)
);

create table if not exists public.cnc_events (
  id bigserial primary key,
  attempt_id uuid not null references public.cnc_attempts(id) on delete cascade,
  kind text not null,
  pos numeric,
  data jsonb,
  at timestamptz not null default now()
);
create index if not exists cnc_events_attempt on public.cnc_events(attempt_id);

create table if not exists public.cnc_instructors (
  email text primary key
);

-- class roster: only listed USNs can start a lesson, with the PIN issued to them (stored as a bcrypt hash)
create table if not exists public.cnc_roster (
  usn text primary key,
  name text not null,
  pin_hash text not null,
  issued_at timestamptz not null default now()
);

-- wrong-PIN log, used to slow down guessing (10 wrong PINs per USN per hour)
create table if not exists public.cnc_pin_fails (
  id bigserial primary key,
  usn text not null,
  at timestamptz not null default now()
);
create index if not exists cnc_pin_fails_usn on public.cnc_pin_fails(usn, at);

-- ---------- RLS ----------
alter table public.cnc_modules     enable row level security;
alter table public.cnc_questions   enable row level security;
alter table public.cnc_attempts    enable row level security;
alter table public.cnc_responses   enable row level security;
alter table public.cnc_events      enable row level security;
alter table public.cnc_instructors enable row level security;
alter table public.cnc_roster      enable row level security;
alter table public.cnc_pin_fails   enable row level security;

-- instructor = signed-in user whose CONFIRMED email is on the allowlist
create or replace function public.cnc_is_instructor() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from auth.users u join public.cnc_instructors i on lower(i.email) = lower(u.email)
                 where u.id = auth.uid() and u.email_confirmed_at is not null);
$$;
revoke all on function public.cnc_is_instructor() from public, anon;
grant execute on function public.cnc_is_instructor() to authenticated;

do $$ declare t text; begin
  foreach t in array array['cnc_modules','cnc_questions','cnc_attempts','cnc_responses','cnc_events','cnc_instructors','cnc_roster','cnc_pin_fails'] loop
    execute format('drop policy if exists instructor_read on public.%I', t);
    execute format('create policy instructor_read on public.%I for select to authenticated using ((select public.cnc_is_instructor()))', t);
  end loop;
end $$;
-- instructors may delete test attempts and open/close a module
drop policy if exists instructor_delete on public.cnc_attempts;
create policy instructor_delete on public.cnc_attempts for delete to authenticated using ((select public.cnc_is_instructor()));
drop policy if exists instructor_update on public.cnc_modules;
create policy instructor_update on public.cnc_modules for update to authenticated using ((select public.cnc_is_instructor())) with check ((select public.cnc_is_instructor()));
drop policy if exists instructor_delete on public.cnc_roster;
create policy instructor_delete on public.cnc_roster for delete to authenticated using ((select public.cnc_is_instructor()));

revoke all on public.cnc_modules, public.cnc_questions, public.cnc_attempts, public.cnc_responses, public.cnc_events, public.cnc_instructors, public.cnc_roster, public.cnc_pin_fails from anon;
revoke all on public.cnc_modules, public.cnc_questions, public.cnc_attempts, public.cnc_responses, public.cnc_events, public.cnc_instructors, public.cnc_roster, public.cnc_pin_fails from authenticated;
grant select on public.cnc_modules, public.cnc_questions, public.cnc_attempts, public.cnc_responses, public.cnc_events, public.cnc_instructors, public.cnc_pin_fails to authenticated;
grant select (usn, name, issued_at) on public.cnc_roster to authenticated;  -- never the PIN hash
grant delete on public.cnc_attempts, public.cnc_roster to authenticated;
grant update (is_open) on public.cnc_modules to authenticated;

-- ---------- helpers ----------
create or replace function public.cnc_auth(p_attempt uuid, p_token uuid)
returns public.cnc_attempts language plpgsql stable security definer set search_path = public as $$
declare a public.cnc_attempts;
begin
  select * into a from public.cnc_attempts where id = p_attempt and token = p_token;
  if not found then raise exception 'invalid attempt' using errcode = '28000'; end if;
  return a;
end $$;
revoke all on function public.cnc_auth(uuid, uuid) from public, anon, authenticated;

-- merge [[a,b],...] intervals
create or replace function public.cnc_merge(p jsonb) returns jsonb
language plpgsql immutable set search_path = public as $$
declare r jsonb := '[]'::jsonb; cur_a numeric; cur_b numeric; x record;
begin
  for x in select (e->>0)::numeric a, (e->>1)::numeric b from jsonb_array_elements(coalesce(p,'[]'::jsonb)) e
           where jsonb_typeof(e) = 'array' and (e->>1)::numeric > (e->>0)::numeric order by 1 loop
    if cur_a is null then cur_a := x.a; cur_b := x.b;
    elsif x.a <= cur_b + 0.75 then cur_b := greatest(cur_b, x.b);
    else r := r || jsonb_build_array(jsonb_build_array(round(cur_a,2), round(cur_b,2))); cur_a := x.a; cur_b := x.b; end if;
  end loop;
  if cur_a is not null then r := r || jsonb_build_array(jsonb_build_array(round(cur_a,2), round(cur_b,2))); end if;
  return r;
end $$;

-- ---------- student RPCs (anon) ----------
-- creates the attempt; internal, called only by cnc_start (after the PIN check) and cnc_retake (after the token check)
create or replace function public.cnc_new_attempt(p_module text, p_usn text, p_name text, p_ua text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m public.cnc_modules; a public.cnc_attempts; n int; today int; best int;
begin
  select * into m from public.cnc_modules where id = p_module;
  if not found then raise exception 'unknown module'; end if;
  if not m.is_open then raise exception 'This lesson is closed by the instructor.'; end if;
  select count(*) into today from public.cnc_attempts where module_id = p_module and usn = p_usn and started_at > now() - interval '1 day';
  if today >= 10 then raise exception 'Too many attempts today. Try again tomorrow.'; end if;
  select count(*), max(score) into n, best from public.cnc_attempts where module_id = p_module and usn = p_usn;
  insert into public.cnc_attempts(module_id, usn, name, attempt_no, total, user_agent)
  values (p_module, p_usn, p_name, n + 1, (select count(*) from public.cnc_questions where module_id = p_module), left(p_ua, 300))
  returning * into a;
  return jsonb_build_object('attempt_id', a.id, 'token', a.token, 'attempt_no', a.attempt_no, 'usn', a.usn, 'name', a.name,
    'previous_best', best, 'duration', m.duration_s, 'title', m.title,
    'questions', (select jsonb_agg(jsonb_build_object('qid', qid, 'scene', scene, 'prompt', prompt, 'options', options) order by ord)
                  from public.cnc_questions where module_id = p_module));
end $$;
revoke all on function public.cnc_new_attempt(text,text,text,text) from public, anon, authenticated;

-- the old version took any USN + typed name; it is removed so only the PIN-checked one remains
drop function if exists public.cnc_start(text,text,text,text);
-- start: the USN must be on the roster and the PIN must match. A wrong PIN is logged (not raised,
-- so the log row is kept) and returns {error}; 10 wrong PINs per USN per hour pause that USN.
create or replace function public.cnc_start(p_module text, p_usn text, p_pin text, p_ua text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_usn text := upper(regexp_replace(coalesce(p_usn,''), '\s', '', 'g')); st public.cnc_roster; fails int;
begin
  if v_usn !~ '^[0-9][A-Z]{2}[0-9]{2}[A-Z]{2,3}[0-9]{3}$' then raise exception 'Enter a valid USN (e.g. 4MT22ME001).'; end if;
  select count(*) into fails from public.cnc_pin_fails where usn = v_usn and at > now() - interval '1 hour';
  if fails >= 10 then raise exception 'Too many wrong PINs for this USN. Wait an hour or ask your instructor for a new PIN.'; end if;
  select * into st from public.cnc_roster where usn = v_usn;
  if not found or st.pin_hash is distinct from crypt(coalesce(p_pin, ''), st.pin_hash) then
    delete from public.cnc_pin_fails where usn = v_usn and at < now() - interval '1 day';
    insert into public.cnc_pin_fails(usn) values (v_usn);
    return jsonb_build_object('error', 'USN or PIN is wrong. Use the PIN your instructor gave you.');
  end if;
  return public.cnc_new_attempt(p_module, v_usn, st.name, p_ua);
end $$;

-- retake: the finished attempt's token proves who the student is, so no PIN is needed again
create or replace function public.cnc_retake(p_attempt uuid, p_token uuid, p_ua text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.cnc_attempts := public.cnc_auth(p_attempt, p_token);
begin
  return public.cnc_new_attempt(a.module_id, a.usn, a.name, p_ua);
end $$;

-- instructor: add students / issue new PINs. p_rows = [{"usn":..,"name":..},...]. Returns each new
-- 6-digit PIN once (only its hash is stored). Issuing again for a USN replaces its PIN.
create or replace function public.cnc_roster_issue(p_rows jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare e jsonb; v_usn text; nm text; pin text; res jsonb := '[]'::jsonb;
begin
  if not public.cnc_is_instructor() then raise exception 'instructors only' using errcode = '42501'; end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) > 500 then raise exception 'send a list of up to 500 students'; end if;
  for e in select * from jsonb_array_elements(p_rows) loop
    v_usn := upper(regexp_replace(coalesce(e->>'usn',''), '\s', '', 'g'));
    nm := btrim(regexp_replace(coalesce(e->>'name',''), '\s+', ' ', 'g'));
    if v_usn !~ '^[0-9][A-Z]{2}[0-9]{2}[A-Z]{2,3}[0-9]{3}$' then raise exception 'Not a valid USN: %', left(v_usn, 20); end if;
    if length(nm) < 2 or length(nm) > 80 then raise exception 'Name missing for %', v_usn; end if;
    pin := lpad(((('x' || encode(gen_random_bytes(4), 'hex'))::bit(32)::bigint % 1000000))::text, 6, '0');
    insert into public.cnc_roster(usn, name, pin_hash, issued_at) values (v_usn, nm, crypt(pin, gen_salt('bf', 8)), now())
      on conflict (usn) do update set name = excluded.name, pin_hash = excluded.pin_hash, issued_at = now();
    delete from public.cnc_pin_fails where usn = v_usn;
    res := res || jsonb_build_array(jsonb_build_object('usn', v_usn, 'name', nm, 'pin', pin));
  end loop;
  return res;
end $$;
revoke all on function public.cnc_roster_issue(jsonb) from public, anon;
grant execute on function public.cnc_roster_issue(jsonb) to authenticated;

create or replace function public.cnc_resume(p_attempt uuid, p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.cnc_attempts := public.cnc_auth(p_attempt, p_token);
begin
  return jsonb_build_object('attempt_id', a.id, 'attempt_no', a.attempt_no, 'usn', a.usn, 'name', a.name,
    'max_pos', a.max_pos_s, 'segments', a.segments, 'completed', a.completed_at is not null, 'score', a.score,
    'duration', (select duration_s from public.cnc_modules where id = a.module_id),
    'questions', (select jsonb_agg(jsonb_build_object('qid', qid, 'scene', scene, 'prompt', prompt, 'options', options) order by ord)
                  from public.cnc_questions where module_id = a.module_id),
    'answered', coalesce((select jsonb_agg(jsonb_build_object('qid', r.qid, 'chosen', r.chosen, 'correct', r.correct,
                    'why', case when r.correct then q.why end))  -- never the key: a retake could reuse it
                  from public.cnc_responses r join public.cnc_questions q on q.module_id = a.module_id and q.qid = r.qid
                  where r.attempt_id = a.id), '[]'::jsonb));
end $$;

create or replace function public.cnc_answer(p_attempt uuid, p_token uuid, p_qid text, p_chosen text, p_time_ms int default null, p_pos numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.cnc_attempts := public.cnc_auth(p_attempt, p_token); q public.cnc_questions; r public.cnc_responses; ok boolean; first boolean := false;
begin
  if a.completed_at is not null then raise exception 'attempt already completed'; end if;
  select * into q from public.cnc_questions where module_id = a.module_id and qid = p_qid;
  if not found then raise exception 'unknown question'; end if;
  if not exists (select 1 from jsonb_array_elements(q.options) o where o->>'id' = p_chosen) then raise exception 'invalid option'; end if;
  ok := (p_chosen = q.answer);
  insert into public.cnc_responses(attempt_id, qid, chosen, correct, time_ms, video_pos)
  values (a.id, p_qid, p_chosen, ok, least(greatest(coalesce(p_time_ms,0),0), 3600000), p_pos)
  on conflict (attempt_id, qid) do nothing
  returning * into r;
  if r.attempt_id is not null then
    first := true;
    update public.cnc_attempts set answered = answered + 1, score = score + (case when ok then 1 else 0 end), last_seen = now() where id = a.id;
  else
    select * into r from public.cnc_responses where attempt_id = a.id and qid = p_qid;
  end if;
  -- only right/wrong goes back. The key and the wrong-option feedback (which often names the
  -- right option) stay in the database, so a throwaway attempt cannot harvest them for a retake.
  return jsonb_build_object('first', first, 'chosen', r.chosen, 'correct', r.correct,
                            'why', case when r.correct then q.why end);
end $$;

create or replace function public.cnc_progress(p_attempt uuid, p_token uuid, p_max_pos numeric, p_segments jsonb,
                                               p_active_s numeric default 0, p_events jsonb default '[]'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.cnc_attempts := public.cnc_auth(p_attempt, p_token); dur numeric; seg jsonb; w numeric; e jsonb; k int := 0;
begin
  select duration_s into dur from public.cnc_modules where id = a.module_id;
  seg := public.cnc_merge(coalesce(a.segments,'[]'::jsonb) || coalesce(p_segments,'[]'::jsonb));
  -- clamp to the video length
  select coalesce(jsonb_agg(jsonb_build_array(greatest(0,(x->>0)::numeric), least(dur,(x->>1)::numeric))), '[]'::jsonb) into seg
    from jsonb_array_elements(seg) x where (x->>0)::numeric < dur;
  select coalesce(sum((x->>1)::numeric - (x->>0)::numeric), 0) into w from jsonb_array_elements(seg) x;
  for e in select * from jsonb_array_elements(coalesce(p_events,'[]'::jsonb)) loop
    k := k + 1; exit when k > 50;
    if (select count(*) from public.cnc_events where attempt_id = a.id) < 2000 then
      insert into public.cnc_events(attempt_id, kind, pos, data) values (a.id, left(e->>'kind', 32), (e->>'pos')::numeric, e->'data');
    end if;
  end loop;
  update public.cnc_attempts set
    segments = seg, watched_s = round(w, 1),
    max_pos_s = least(dur, greatest(max_pos_s, coalesce(p_max_pos, 0))),
    active_s = active_s + least(greatest(coalesce(p_active_s, 0), 0), 120),
    seek_blocked = seek_blocked + (select count(*) from jsonb_array_elements(coalesce(p_events,'[]'::jsonb)) x where x->>'kind' = 'seek_blocked'),
    tab_hidden   = tab_hidden   + (select count(*) from jsonb_array_elements(coalesce(p_events,'[]'::jsonb)) x where x->>'kind' = 'tab_hidden'),
    rewinds      = rewinds      + (select count(*) from jsonb_array_elements(coalesce(p_events,'[]'::jsonb)) x where x->>'kind' in ('rewatch','rewind')),
    last_seen = now()
  where id = a.id;
  return jsonb_build_object('watched_s', round(w,1), 'duration', dur);
end $$;

create or replace function public.cnc_complete(p_attempt uuid, p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.cnc_attempts := public.cnc_auth(p_attempt, p_token); dur numeric;
begin
  select duration_s into dur from public.cnc_modules where id = a.module_id;
  if a.answered < a.total then raise exception 'answer all questions first'; end if;
  update public.cnc_attempts set completed_at = coalesce(completed_at, now()), last_seen = now() where id = a.id returning * into a;
  return jsonb_build_object('score', a.score, 'total', a.total, 'watched_pct', round(100 * a.watched_s / nullif(dur,0)),
    'attempt_no', a.attempt_no, 'completed_at', a.completed_at,
    'best', (select max(score) from public.cnc_attempts where module_id = a.module_id and usn = a.usn));
end $$;

revoke all on function public.cnc_start(text,text,text,text), public.cnc_retake(uuid,uuid,text), public.cnc_resume(uuid,uuid), public.cnc_answer(uuid,uuid,text,text,int,numeric),
  public.cnc_progress(uuid,uuid,numeric,jsonb,numeric,jsonb), public.cnc_complete(uuid,uuid), public.cnc_merge(jsonb) from public;
revoke all on function public.cnc_merge(jsonb) from anon, authenticated;
grant execute on function public.cnc_start(text,text,text,text), public.cnc_retake(uuid,uuid,text), public.cnc_resume(uuid,uuid), public.cnc_answer(uuid,uuid,text,text,int,numeric),
  public.cnc_progress(uuid,uuid,numeric,jsonb,numeric,jsonb), public.cnc_complete(uuid,uuid) to anon, authenticated;

-- ---------- lesson ----------
insert into public.cnc_modules(id,title,duration_s) values ('tnrc-v1','Tool Nose Radius Compensation (G41/G42/G40)',346.625)
 on conflict (id) do update set title=excluded.title, duration_s=excluded.duration_s;
-- The 8 questions with their answer key are loaded from your PRIVATE supabase/answers.sql
-- (git-ignored; format in supabase/answers.sql.example). Run it right after this file.

-- Who may open the instructor dashboard (must be a CONFIRMED Supabase Auth user in this project)
insert into public.cnc_instructors(email) values ('nayak.vignesh113@gmail.com') on conflict do nothing;
commit;
