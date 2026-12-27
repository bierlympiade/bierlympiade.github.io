-- Schätzfragen, feste Startfrage und Turnierplan. Baut auf schema.sql auf.

alter table quiz.questions
  add column if not exists kind text not null default 'mc' check (kind in ('mc', 'num')),
  add column if not exists pinned boolean not null default false,
  add column if not exists num numeric,
  add column if not exists unit text not null default '',
  add column if not exists info text not null default '';
alter table quiz.questions alter column answers drop not null, alter column correct drop not null;
alter table quiz.questions drop constraint if exists questions_kind_ok;
alter table quiz.questions add constraint questions_kind_ok check (
  (kind = 'mc' and answers is not null and correct is not null) or (kind = 'num' and num is not null));

alter table quiz.answers alter column choice drop not null;
alter table quiz.answers add column if not exists guess numeric;

create table if not exists quiz.t_teams (
  id text primary key,
  name text not null,
  members text not null default '',
  extra int not null default 0 check (extra between 0 and 3)
);
create table if not exists quiz.t_games (
  id int primary key,
  round int not null,
  at text not null,
  station text not null,
  a text not null references quiz.t_teams(id),
  b text not null references quiz.t_teams(id),
  winner text,
  check (winner is null or winner in (a, b))
);
alter table quiz.t_teams enable row level security;
alter table quiz.t_games enable row level security;

-- ---------- Helfer ----------
create or replace function quiz._points(p_ms numeric) returns int
language sql immutable set search_path = '' as $$
  select case when p_ms < 500 then 1000 else round(1000 * (1 - p_ms / 40000.0))::int end
$$;

drop function if exists quiz._pick(bigint[], int);
create or replace function quiz._pick(p_exclude bigint[], p_n int, p_kind text) returns bigint[]
language sql set search_path = '' as $$
  select coalesce(array_agg(id order by r), '{}') from (
    select id, random() as r from (
      select id from quiz.questions
      where active and not pinned and id <> all (p_exclude) and (p_kind is null or kind = p_kind)
      order by last_used_at asc nulls first, random()
      limit p_n
    ) a
  ) b
$$;

-- Ersatz für eine Frage: möglichst dieselbe Art, sonst irgendeine.
create or replace function quiz._replacement(p_exclude bigint[], p_id bigint) returns bigint
language plpgsql set search_path = '' as $$
declare k text; r bigint[];
begin
  select kind into k from quiz.questions where id = p_id;
  r := quiz._pick(p_exclude, 1, k);
  if cardinality(r) = 0 then r := quiz._pick(p_exclude, 1, null); end if;
  return r[1];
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
    update quiz.games set phase = 'reveal', reveal_end = clock_timestamp() + interval '10 seconds' where id = g.id;
  elsif g.idx + 1 >= cardinality(g.question_ids) then
    update quiz.games set phase = 'final' where id = g.id;
  else
    perform quiz._open(g.id, g.idx + 1, interval '4 seconds');
  end if;
end $$;

-- ---------- Spiel ----------
create or replace function public.bq_state(p_code text, p_token uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare g quiz.games; q quiz.questions; me int; shown boolean; r jsonb;
begin
  g := quiz._game(p_code);
  if p_token is not null then
    select slot into me from quiz.teams where game_id = g.id and token = p_token;
    update quiz.teams set last_seen = clock_timestamp()
     where game_id = g.id and slot = me and last_seen < clock_timestamp() - interval '3 seconds';
  end if;
  perform quiz._tick(g.id);
  select * into g from quiz.games where id = g.id;
  shown := g.phase in ('reveal', 'final');

  r := jsonb_build_object(
    'now', quiz._ms(clock_timestamp()), 'code', g.code, 'phase', g.phase, 'idx', g.idx,
    'total', cardinality(g.question_ids), 'paused', g.paused, 'me', me,
    'q_start', quiz._ms(g.q_start), 'q_end', quiz._ms(g.q_end), 'reveal_end', quiz._ms(g.reveal_end),
    'pool', (select count(*) from quiz.questions where active),
    'teams', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'slot', t.slot, 'name', t.name,
        'online', t.last_seen > clock_timestamp() - interval '12 seconds',
        'ready', t.ready_idx = g.idx,
        'answered', a.slot is not null,
        'choice', case when shown or t.slot = me then a.choice end,
        'guess', case when shown or t.slot = me then a.guess end,
        'ms', case when shown then a.ms end,
        'ok', case when shown then a.ok end,
        'points', case when shown then coalesce(a.points, 0) end,
        'score', (select coalesce(sum(x.points), 0) from quiz.answers x
                   where x.game_id = g.id and x.slot = t.slot and (shown or x.idx < g.idx))
      ) order by t.slot), '[]')
      from quiz.teams t
      left join quiz.answers a on a.game_id = g.id and a.slot = t.slot and a.idx = g.idx
      where t.game_id = g.id)
  );

  if g.phase in ('question', 'reveal') then
    select * into q from quiz.questions where id = g.question_ids[g.idx + 1];
    r := r || jsonb_build_object('qid', q.id, 'category', q.category, 'question', q.question, 'kind', q.kind,
      'answers', to_jsonb(q.answers), 'unit', q.unit,
      'correct', case when shown then q.correct end, 'num', case when shown then q.num end,
      'info', case when shown then q.info end);
  elsif g.phase = 'final' then
    r := r || jsonb_build_object('rounds', (
      select jsonb_agg(jsonb_build_object(
        'question', x.question, 'kind', x.kind, 'answer', x.answers[x.correct + 1], 'num', x.num, 'unit', x.unit,
        'a', (select jsonb_build_object('ok', a.ok, 'ms', a.ms, 'points', a.points, 'text', x.answers[a.choice + 1], 'guess', a.guess)
                from quiz.answers a where a.game_id = g.id and a.idx = u.n - 1 and a.slot = 1),
        'b', (select jsonb_build_object('ok', a.ok, 'ms', a.ms, 'points', a.points, 'text', x.answers[a.choice + 1], 'guess', a.guess)
                from quiz.answers a where a.game_id = g.id and a.idx = u.n - 1 and a.slot = 2)
      ) order by u.n)
      from unnest(g.question_ids) with ordinality u(qid, n) join quiz.questions x on x.id = u.qid));
  end if;
  return r;
end $$;

create or replace function public.bq_create(p_name text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c text; gid uuid; tok uuid; nm text := quiz._clean(p_name, 32, 'Der Teamname');
begin
  delete from quiz.games where created_at < now() - interval '3 days';
  for i in 1..40 loop
    c := lpad(floor(random() * 10000)::int::text, 4, '0');
    insert into quiz.games (code) values (c) on conflict (code) do nothing returning id into gid;
    exit when gid is not null;
  end loop;
  if gid is null then raise exception 'Gerade ist kein Spielcode frei. Versucht es noch einmal.'; end if;
  insert into quiz.teams (game_id, slot, name) values (gid, 1, nm) returning token into tok;
  return jsonb_build_object('code', c, 'token', tok, 'slot', 1);
end $$;

create or replace function public.bq_join(p_code text, p_name text, p_takeover int default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare g quiz.games; tok uuid; s int; nm text;
begin
  g := quiz._game(p_code);
  perform 1 from quiz.games where id = g.id for update;
  if p_takeover is not null then
    update quiz.teams set token = gen_random_uuid(), last_seen = clock_timestamp()
     where game_id = g.id and slot = p_takeover and last_seen < clock_timestamp() - interval '12 seconds'
     returning token, slot into tok, s;
    if tok is null then raise exception 'Dieses Team ist gerade verbunden.'; end if;
    return jsonb_build_object('code', g.code, 'token', tok, 'slot', s);
  end if;
  select min(x) into s from (values (1), (2)) v(x)
   where not exists (select 1 from quiz.teams where game_id = g.id and slot = v.x);
  if s is null then
    return jsonb_build_object('full', true, 'teams', (
      select jsonb_agg(jsonb_build_object('slot', slot, 'name', name,
        'online', last_seen > clock_timestamp() - interval '12 seconds') order by slot)
      from quiz.teams where game_id = g.id));
  end if;
  nm := quiz._clean(p_name, 32, 'Der Teamname');
  insert into quiz.teams (game_id, slot, name) values (g.id, s, nm) returning token into tok;
  return jsonb_build_object('code', g.code, 'token', tok, 'slot', s);
end $$;

create or replace function public.bq_rename(p_code text, p_token uuid, p_name text) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games := quiz._game(p_code); s int := quiz._slot(g.id, p_token);
begin
  update quiz.teams set name = quiz._clean(p_name, 32, 'Der Teamname') where game_id = g.id and slot = s;
end $$;

-- 20 Fragen: zuerst die feste Startfrage, jede fünfte ist eine Schätzfrage, der Rest Auswahlfragen.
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
  perform quiz._open(g.id, 0, interval '5 seconds');
end $$;

drop function if exists public.bq_answer(text, uuid, int, int, int);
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
  used := least(20000, greatest(0, srv - 1500, least(coalesce(p_ms, 20000), srv + 300)));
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

-- ---------- Fragen verwalten ----------
create or replace function public.bq_questions(p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform quiz._check_pin(p_pin);
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'category', category, 'question', question,
    'answers', to_jsonb(answers), 'correct', correct, 'active', active, 'played', last_used_at is not null,
    'kind', kind, 'num', num, 'unit', unit, 'info', info, 'pinned', pinned)
    order by pinned desc, id desc), '[]') from quiz.questions);
end $$;

drop function if exists public.bq_question_save(text, text, text, text[], int, bigint, text);
create or replace function public.bq_question_save(p_pin text, p_category text, p_question text, p_answers text[] default null,
  p_correct int default null, p_id bigint default null, p_code text default null,
  p_kind text default 'mc', p_num numeric default null, p_unit text default '', p_info text default '') returns bigint
language plpgsql security definer set search_path = '' as $$
declare v bigint; g quiz.games; a text[]; pos int; c text; qu text; un text; inf text;
begin
  perform quiz._check_pin(p_pin);
  c := quiz._clean(p_category, 60, 'Die Kategorie');
  qu := quiz._clean(p_question, 240, 'Die Frage');
  if p_kind = 'num' then
    if p_num is null then raise exception 'Die richtige Zahl fehlt.'; end if;
    p_correct := null;
    un := left(btrim(coalesce(p_unit, '')), 20);
    inf := left(btrim(coalesce(p_info, '')), 200);
  else
    if coalesce(array_length(p_answers, 1), 0) <> 4 then raise exception 'Es braucht genau vier Antworten.'; end if;
    if p_correct is null or p_correct not between 0 and 3 then raise exception 'Markiert die richtige Antwort.'; end if;
    select array_agg(quiz._clean(x, 80, 'Eine Antwort') order by n) into a from unnest(p_answers) with ordinality u(x, n);
    p_num := null; un := ''; inf := '';
  end if;
  if p_id is not null then
    update quiz.questions set category = c, question = qu, answers = a, correct = p_correct,
           kind = p_kind, num = p_num, unit = un, info = inf
     where id = p_id returning id into v;
    if v is null then raise exception 'Diese Frage gibt es nicht mehr.'; end if;
    return v;
  end if;
  insert into quiz.questions (category, question, answers, correct, kind, num, unit, info)
  values (c, qu, a, p_correct, p_kind, p_num, un, inf) returning id into v;
  if p_code is not null then
    select * into g from quiz.games where code = p_code for update;
    if found and g.phase in ('question', 'reveal') and g.idx + 1 < cardinality(g.question_ids) then
      pos := g.idx + 2 + floor(random() * (cardinality(g.question_ids) - g.idx - 1))::int;
      update quiz.games set question_ids[pos] = v where id = g.id;
    end if;
  end if;
  return v;
end $$;

create or replace function public.bq_question_delete(p_pin text, p_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games; pos int; repl bigint;
begin
  perform quiz._check_pin(p_pin);
  update quiz.questions set active = false where id = p_id;
  for g in select * from quiz.games where phase in ('question', 'reveal') and p_id = any (question_ids) for update loop
    pos := array_position(g.question_ids, p_id);
    if pos > g.idx + 1 then
      repl := quiz._replacement(g.question_ids, p_id);
      if repl is not null then
        update quiz.games set question_ids[pos] = repl where id = g.id;
      else
        update quiz.games set question_ids = array_remove(question_ids, p_id) where id = g.id;
      end if;
    end if;
  end loop;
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
  perform quiz._open(g.id, g.idx, interval '4 seconds');
end $$;

-- ---------- Turnier ----------
create or replace function public.bq_table() returns jsonb
language sql security definer set search_path = '' as $$
  select jsonb_build_object(
    'teams', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'members', members, 'extra', extra) order by id), '[]') from quiz.t_teams),
    'games', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'round', round, 'at', at, 'station', station, 'a', a, 'b', b, 'winner', winner) order by id), '[]') from quiz.t_games))
$$;

create or replace function public.bq_result(p_pin text, p_id int, p_winner text default null) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform quiz._check_pin(p_pin);
  update quiz.t_games set winner = p_winner where id = p_id;
end $$;

create or replace function public.bq_extra(p_pin text, p_team text, p_extra int) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform quiz._check_pin(p_pin);
  update quiz.t_teams set extra = greatest(0, least(3, p_extra)) where id = p_team;
end $$;

create or replace function public.bq_team(p_pin text, p_team text, p_name text, p_members text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform quiz._check_pin(p_pin);
  update quiz.t_teams set name = quiz._clean(p_name, 32, 'Der Teamname'),
         members = left(btrim(regexp_replace(coalesce(p_members, ''), '\s+', ' ', 'g')), 120) where id = p_team;
end $$;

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
