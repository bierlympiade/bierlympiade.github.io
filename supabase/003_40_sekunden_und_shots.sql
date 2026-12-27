-- 40 Sekunden Antwortzeit, etwas längere Pausen, Shots statt Trichtern (0,5 Punkte pro Shot, höchstens 6 zählen)

-- ---------- Zeiten ----------
create or replace function quiz._limit_ms() returns int
language sql immutable set search_path = '' as $$ select 40000 $$;

-- 1000 Punkte bei sofortiger Antwort, linear fallend auf 500 am Ende der Zeit.
create or replace function quiz._points(p_ms numeric) returns int
language sql stable set search_path = '' as $$
  select case when p_ms < 500 then 1000 else round(1000 * (1 - p_ms / (2.0 * quiz._limit_ms())))::int end
$$;

create or replace function quiz._open(p_game uuid, p_idx int, p_lead interval) returns void
language plpgsql set search_path = '' as $$
declare t timestamptz := clock_timestamp() + p_lead; q bigint;
begin
  update quiz.games
     set phase = 'question', idx = p_idx, q_start = t, q_end = t + quiz._limit_ms() * interval '1 millisecond',
         reveal_end = null, paused = false
   where id = p_game returning question_ids[p_idx + 1] into q;
  update quiz.questions set last_used_at = clock_timestamp() where id = q;
end $$;

create or replace function quiz._tick(p_game uuid) returns void
language plpgsql set search_path = '' as $$
declare g quiz.games; q quiz.questions; n int; t timestamptz; d numeric;
begin
  select * into g from quiz.games where id = p_game;
  t := clock_timestamp();
  if g.phase = 'question' then
    select count(*) into n from quiz.answers where game_id = g.id and idx = g.idx;
    if n < 2 and t < g.q_end + interval '700 milliseconds' then return; end if;
  elsif g.phase = 'reveal' and not g.paused then
    select count(*) into n from quiz.teams where game_id = g.id and ready_idx = g.idx;
    if n < 2 and t < g.reveal_end then return; end if;
  else
    return;
  end if;

  perform 1 from quiz.games where id = p_game and phase = g.phase and idx = g.idx
     and paused = g.paused and q_start is not distinct from g.q_start for update;
  if not found then return; end if;

  if g.phase = 'question' then
    -- Schätzfrage: Nur das nähere Team punktet, bei gleichem Abstand beide.
    select * into q from quiz.questions where id = g.question_ids[g.idx + 1];
    if q.kind = 'num' then
      select min(abs(guess - q.num)) into d from quiz.answers where game_id = g.id and idx = g.idx;
      update quiz.answers set ok = abs(guess - q.num) = d,
             points = case when abs(guess - q.num) = d then quiz._points(ms) else 0 end
       where game_id = g.id and idx = g.idx;
    end if;
    update quiz.games set phase = 'reveal', reveal_end = clock_timestamp() + interval '14 seconds' where id = g.id;
  elsif g.idx + 1 >= cardinality(g.question_ids) then
    update quiz.games set phase = 'final' where id = g.id;
  else
    perform quiz._open(g.id, g.idx + 1, interval '5 seconds');
  end if;
end $$;

create or replace function public.bq_start(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games := quiz._game(p_code); ids bigint[]; mc bigint[]; nu bigint[]; x bigint;
begin
  perform quiz._slot(g.id, p_token);
  select * into g from quiz.games where id = g.id for update;
  if g.phase <> 'lobby' then return; end if;
  if (select count(*) from quiz.teams where game_id = g.id) < 2 then
    raise exception 'Das zweite Team fehlt noch.';
  end if;
  select coalesce(array_agg(id), '{}') into ids from (select id from quiz.questions where active and pinned order by id limit 1) p;
  nu := quiz._pick('{}', 4, 'num');
  mc := quiz._pick('{}', 20, 'mc');
  for i in cardinality(ids) + 1 .. 20 loop
    x := null;
    if (i % 5 = 0 and cardinality(nu) > 0) or cardinality(mc) = 0 then x := nu[1]; nu := nu[2:]; end if;
    if x is null then x := mc[1]; mc := mc[2:]; end if;
    exit when x is null;
    ids := ids || x;
  end loop;
  if cardinality(ids) = 0 then raise exception 'Der Fragenpool ist leer.'; end if;
  update quiz.games set question_ids = ids where id = g.id;
  perform quiz._open(g.id, 0, interval '6 seconds');
end $$;

create or replace function public.bq_answer(p_code text, p_token uuid, p_idx int, p_choice int default null,
  p_ms int default null, p_guess numeric default null) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games := quiz._game(p_code); s int := quiz._slot(g.id, p_token); q quiz.questions;
        t timestamptz := clock_timestamp(); srv numeric; used numeric; good boolean;
begin
  select * into g from quiz.games where id = g.id for update;
  if g.phase <> 'question' or g.idx <> p_idx
     or t < g.q_start - interval '300 milliseconds' or t > g.q_end + interval '1 second' then return; end if;
  srv := extract(epoch from t - g.q_start) * 1000;
  used := least(quiz._limit_ms(), greatest(0, srv - 1500, least(coalesce(p_ms, quiz._limit_ms()), srv + 300)));
  select * into q from quiz.questions where id = g.question_ids[g.idx + 1];
  if q.kind = 'num' then
    if p_guess is null then return; end if;
    insert into quiz.answers (game_id, idx, slot, guess, ms, ok, points)
    values (g.id, g.idx, s, p_guess, used::int, false, 0) on conflict do nothing;
  else
    if p_choice is null then return; end if;
    good := q.correct = p_choice;
    insert into quiz.answers (game_id, idx, slot, choice, ms, ok, points)
    values (g.id, g.idx, s, p_choice, used::int, good, case when good then quiz._points(used) else 0 end)
    on conflict do nothing;
  end if;
  perform quiz._tick(g.id);
end $$;

create or replace function public.bq_strike(p_pin text, p_code text, p_idx int) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games; old bigint; repl bigint;
begin
  perform quiz._check_pin(p_pin);
  select * into g from quiz.games where code = p_code for update;
  if not found or g.phase not in ('question', 'reveal') or g.idx <> p_idx then return; end if;
  old := g.question_ids[g.idx + 1];
  repl := quiz._replacement(g.question_ids, old);
  update quiz.questions set active = false where id = old;
  delete from quiz.answers where game_id = g.id and idx = g.idx;
  update quiz.teams set ready_idx = -1 where game_id = g.id;
  if repl is not null then
    update quiz.games set question_ids[g.idx + 1] = repl where id = g.id;
  else
    update quiz.games set question_ids = array_remove(question_ids, old) where id = g.id returning * into g;
    if g.idx >= cardinality(g.question_ids) then
      update quiz.games set phase = 'final' where id = g.id;
      return;
    end if;
  end if;
  perform quiz._open(g.id, g.idx, interval '5 seconds');
end $$;

-- ---------- Shots ----------
alter table quiz.t_teams drop constraint if exists t_teams_extra_check;
alter table quiz.t_teams rename column extra to shots;
update quiz.t_teams set shots = shots * 2;
alter table quiz.t_teams add constraint t_teams_shots_check check (shots between 0 and 6);
drop function if exists public.bq_extra(text, text, int);

create or replace function public.bq_shots(p_pin text, p_team text, p_shots int) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform quiz._check_pin(p_pin);
  update quiz.t_teams set shots = greatest(0, least(6, p_shots)) where id = p_team;
end $$;

create or replace function public.bq_table() returns jsonb
language sql security definer set search_path = '' as $$
  select jsonb_build_object(
    'teams', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'members', members, 'shots', shots, 'extra', shots * 0.5) order by id), '[]') from quiz.t_teams),
    'games', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'round', round, 'at', at, 'station', station, 'a', a, 'b', b, 'winner', winner) order by id), '[]') from quiz.t_games))
$$;

-- ---------- Rechte ----------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig, n.nspname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'quiz' or (n.nspname = 'public' and p.proname like 'bq\_%') loop
    execute format('revoke all on function %s from public', f.sig);
    if f.nspname = 'public' then execute format('grant execute on function %s to anon, authenticated', f.sig); end if;
  end loop;
end $$;
