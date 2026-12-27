-- Bierlympiade-Quiz: Tabellen liegen im nicht öffentlichen Schema "quiz".
-- Die Website spricht ausschliesslich mit den public.bq_*-Funktionen.
create schema if not exists quiz;
revoke all on schema quiz from public;

create table if not exists quiz.settings (key text primary key, value text not null);

create table if not exists quiz.questions (
  id bigint generated always as identity primary key,
  code text unique,
  category text not null,
  question text not null,
  answers text[] not null check (array_length(answers, 1) = 4),
  correct smallint not null check (correct between 0 and 3),
  active boolean not null default true,
  last_used_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists quiz.games (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  phase text not null default 'lobby' check (phase in ('lobby','question','reveal','final')),
  idx int not null default 0,
  question_ids bigint[] not null default '{}',
  q_start timestamptz,
  q_end timestamptz,
  reveal_end timestamptz,
  paused boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists quiz.teams (
  game_id uuid not null references quiz.games(id) on delete cascade,
  slot smallint not null check (slot in (1, 2)),
  name text not null,
  token uuid not null default gen_random_uuid(),
  ready_idx int not null default -1,
  last_seen timestamptz not null default now(),
  primary key (game_id, slot)
);

create table if not exists quiz.answers (
  game_id uuid not null references quiz.games(id) on delete cascade,
  idx int not null,
  slot smallint not null,
  choice smallint not null check (choice between 0 and 3),
  ms int not null,
  ok boolean not null,
  points int not null,
  primary key (game_id, idx, slot)
);

alter table quiz.settings enable row level security;
alter table quiz.questions enable row level security;
alter table quiz.games enable row level security;
alter table quiz.teams enable row level security;
alter table quiz.answers enable row level security;

-- ---------- interne Helfer ----------
create or replace function quiz._ms(t timestamptz) returns bigint
language sql immutable set search_path = '' as $$
  select (extract(epoch from t) * 1000)::bigint
$$;

create or replace function quiz._clean(p text, p_max int, p_label text) returns text
language plpgsql immutable set search_path = '' as $$
declare v text := btrim(regexp_replace(coalesce(p, ''), '\s+', ' ', 'g'));
begin
  if v = '' then raise exception '% fehlt.', p_label; end if;
  return left(v, p_max);
end $$;

create or replace function quiz._check_pin(p_pin text) returns void
language plpgsql set search_path = '' as $$
begin
  if not exists (select 1 from quiz.settings where key = 'pin' and value = p_pin) then
    perform pg_sleep(0.5);
    raise exception 'Die PIN stimmt nicht.';
  end if;
end $$;

create or replace function quiz._game(p_code text) returns quiz.games
language plpgsql set search_path = '' as $$
declare g quiz.games;
begin
  select * into g from quiz.games where code = btrim(p_code);
  if not found then raise exception 'Dieses Match gibt es nicht. Prüft den Spielcode.'; end if;
  return g;
end $$;

create or replace function quiz._slot(p_game uuid, p_token uuid) returns int
language plpgsql set search_path = '' as $$
declare s int;
begin
  select slot into s from quiz.teams where game_id = p_game and token = p_token;
  if s is null then raise exception 'Dieses Gerät gehört zu keinem Team in diesem Match.'; end if;
  return s;
end $$;

-- Noch nie gespielte Fragen zuerst, danach die am längsten nicht gespielten.
create or replace function quiz._pick(p_exclude bigint[], p_n int) returns bigint[]
language sql set search_path = '' as $$
  select coalesce(array_agg(id order by r), '{}') from (
    select id, random() as r from (
      select id from quiz.questions
      where active and id <> all (p_exclude)
      order by last_used_at asc nulls first, random()
      limit p_n
    ) a
  ) b
$$;

create or replace function quiz._open(p_game uuid, p_idx int, p_lead interval) returns void
language plpgsql set search_path = '' as $$
declare t timestamptz := clock_timestamp() + p_lead; q bigint;
begin
  update quiz.games
     set phase = 'question', idx = p_idx, q_start = t, q_end = t + interval '20 seconds',
         reveal_end = null, paused = false
   where id = p_game returning question_ids[p_idx + 1] into q;
  update quiz.questions set last_used_at = clock_timestamp() where id = q;
end $$;

-- Zeitgesteuerte Übergänge. Jede Abfrage eines Geräts stösst sie an.
create or replace function quiz._tick(p_game uuid) returns void
language plpgsql set search_path = '' as $$
declare g quiz.games; n int; t timestamptz;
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

  -- Übergang fällig: Zeile sperren und erneut prüfen, damit er nur einmal passiert.
  perform 1 from quiz.games where id = p_game and phase = g.phase and idx = g.idx
     and paused = g.paused and q_start is not distinct from g.q_start for update;
  if not found then return; end if;

  if g.phase = 'question' then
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
    r := r || jsonb_build_object('qid', q.id, 'category', q.category, 'question', q.question,
      'answers', to_jsonb(q.answers), 'correct', case when shown then q.correct end);
  elsif g.phase = 'final' then
    r := r || jsonb_build_object('rounds', (
      select jsonb_agg(jsonb_build_object(
        'question', x.question, 'answer', x.answers[x.correct + 1],
        'a', (select jsonb_build_object('ok', a.ok, 'ms', a.ms, 'points', a.points, 'text', x.answers[a.choice + 1])
                from quiz.answers a where a.game_id = g.id and a.idx = u.n - 1 and a.slot = 1),
        'b', (select jsonb_build_object('ok', a.ok, 'ms', a.ms, 'points', a.points, 'text', x.answers[a.choice + 1])
                from quiz.answers a where a.game_id = g.id and a.idx = u.n - 1 and a.slot = 2)
      ) order by u.n)
      from unnest(g.question_ids) with ordinality u(qid, n) join quiz.questions x on x.id = u.qid));
  end if;
  return r;
end $$;

create or replace function public.bq_create(p_name text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c text; gid uuid; tok uuid; nm text := quiz._clean(p_name, 24, 'Der Teamname');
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

-- Freien Platz nehmen. Ist das Match voll, kann ein Gerät ein Team übernehmen, das offline ist.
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
  nm := quiz._clean(p_name, 24, 'Der Teamname');
  insert into quiz.teams (game_id, slot, name) values (g.id, s, nm) returning token into tok;
  return jsonb_build_object('code', g.code, 'token', tok, 'slot', s);
end $$;

create or replace function public.bq_rename(p_code text, p_token uuid, p_name text) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games := quiz._game(p_code); s int := quiz._slot(g.id, p_token);
begin
  update quiz.teams set name = quiz._clean(p_name, 24, 'Der Teamname') where game_id = g.id and slot = s;
end $$;

create or replace function public.bq_start(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games := quiz._game(p_code); ids bigint[];
begin
  perform quiz._slot(g.id, p_token);
  select * into g from quiz.games where id = g.id for update;
  if g.phase <> 'lobby' then return; end if;
  if (select count(*) from quiz.teams where game_id = g.id) < 2 then
    raise exception 'Das zweite Team fehlt noch.';
  end if;
  ids := quiz._pick('{}', 20);
  if cardinality(ids) = 0 then raise exception 'Der Fragenpool ist leer.'; end if;
  update quiz.games set question_ids = ids where id = g.id;
  perform quiz._open(g.id, 0, interval '5 seconds');
end $$;

create or replace function public.bq_answer(p_code text, p_token uuid, p_idx int, p_choice int, p_ms int) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games := quiz._game(p_code); s int := quiz._slot(g.id, p_token);
        t timestamptz := clock_timestamp(); srv numeric; used numeric; good boolean;
begin
  if g.phase <> 'question' or g.idx <> p_idx
     or t < g.q_start - interval '300 milliseconds' or t > g.q_end + interval '1 second' then return; end if;
  -- Gemessen wird auf dem Gerät, damit langsames WLAN nichts kostet; der Server begrenzt die Abweichung.
  srv := extract(epoch from t - g.q_start) * 1000;
  used := least(20000, greatest(0, srv - 1500, least(coalesce(p_ms, 20000), srv + 300)));
  select correct = p_choice into good from quiz.questions where id = g.question_ids[g.idx + 1];
  insert into quiz.answers (game_id, idx, slot, choice, ms, ok, points)
  values (g.id, g.idx, s, p_choice, used::int, good,
          case when not good then 0 when used < 500 then 1000 else round(1000 * (1 - used / 40000)) end)
  on conflict do nothing;
  perform quiz._tick(g.id);
end $$;

create or replace function public.bq_ready(p_code text, p_token uuid, p_idx int) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games := quiz._game(p_code); s int := quiz._slot(g.id, p_token);
begin
  if g.phase = 'reveal' and g.idx = p_idx then
    update quiz.teams set ready_idx = p_idx where game_id = g.id and slot = s;
    perform quiz._tick(g.id);
  end if;
end $$;

-- Pause hält das Match nach der laufenden Frage an.
create or replace function public.bq_pause(p_code text, p_paused boolean, p_token uuid default null, p_pin text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games := quiz._game(p_code);
begin
  if p_token is not null then perform quiz._slot(g.id, p_token); else perform quiz._check_pin(p_pin); end if;
  if g.phase not in ('question', 'reveal') then return; end if;
  update quiz.games set paused = p_paused,
         reveal_end = case when phase = 'reveal' and not p_paused then clock_timestamp() + interval '5 seconds' else reveal_end end
   where id = g.id and paused <> p_paused;
end $$;

create or replace function public.bq_rematch(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games := quiz._game(p_code);
begin
  perform quiz._slot(g.id, p_token);
  if g.phase <> 'final' then return; end if;
  delete from quiz.answers where game_id = g.id;
  update quiz.teams set ready_idx = -1 where game_id = g.id;
  update quiz.games set phase = 'lobby', idx = 0, question_ids = '{}', q_start = null, q_end = null,
         reveal_end = null, paused = false, created_at = now() where id = g.id;
end $$;

-- ---------- Fragen verwalten (mit PIN) ----------
create or replace function public.bq_questions(p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform quiz._check_pin(p_pin);
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'category', category, 'question', question,
    'answers', to_jsonb(answers), 'correct', correct, 'active', active, 'played', last_used_at is not null)
    order by id desc), '[]') from quiz.questions);
end $$;

create or replace function public.bq_question_save(p_pin text, p_category text, p_question text, p_answers text[],
  p_correct int, p_id bigint default null, p_code text default null) returns bigint
language plpgsql security definer set search_path = '' as $$
declare v bigint; g quiz.games; a text[]; pos int;
begin
  perform quiz._check_pin(p_pin);
  if coalesce(array_length(p_answers, 1), 0) <> 4 then raise exception 'Es braucht genau vier Antworten.'; end if;
  if p_correct is null or p_correct not between 0 and 3 then raise exception 'Markiert die richtige Antwort.'; end if;
  select array_agg(quiz._clean(x, 80, 'Eine Antwort') order by n) into a from unnest(p_answers) with ordinality u(x, n);
  if p_id is not null then
    update quiz.questions set category = quiz._clean(p_category, 60, 'Die Kategorie'),
      question = quiz._clean(p_question, 240, 'Die Frage'), answers = a, correct = p_correct
     where id = p_id returning id into v;
    if v is null then raise exception 'Diese Frage gibt es nicht mehr.'; end if;
    return v;
  end if;
  insert into quiz.questions (category, question, answers, correct)
  values (quiz._clean(p_category, 60, 'Die Kategorie'), quiz._clean(p_question, 240, 'Die Frage'), a, p_correct)
  returning id into v;
  -- Auf Wunsch gleich ins laufende Match: ersetzt eine zufällige noch kommende Frage.
  if p_code is not null then
    select * into g from quiz.games where code = p_code for update;
    if found and g.phase in ('question', 'reveal') and g.idx + 1 < cardinality(g.question_ids) then
      pos := g.idx + 2 + floor(random() * (cardinality(g.question_ids) - g.idx - 1))::int;
      update quiz.games set question_ids[pos] = v where id = g.id;
    end if;
  end if;
  return v;
end $$;

-- Löschen ist umkehrbar. In laufenden Matches wird eine noch kommende Frage sofort ausgetauscht.
create or replace function public.bq_question_delete(p_pin text, p_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games; pos int; repl bigint[];
begin
  perform quiz._check_pin(p_pin);
  update quiz.questions set active = false where id = p_id;
  for g in select * from quiz.games where phase in ('question', 'reveal') and p_id = any (question_ids) for update loop
    pos := array_position(g.question_ids, p_id);
    if pos > g.idx + 1 then
      repl := quiz._pick(g.question_ids, 1);
      if cardinality(repl) = 1 then
        update quiz.games set question_ids[pos] = repl[1] where id = g.id;
      else
        update quiz.games set question_ids = array_remove(question_ids, p_id) where id = g.id;
      end if;
    end if;
  end loop;
end $$;

create or replace function public.bq_question_restore(p_pin text, p_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform quiz._check_pin(p_pin);
  update quiz.questions set active = true where id = p_id;
end $$;

-- Aktuelle Frage streichen: raus aus dem Pool, keine Punkte, Ersatzfrage an derselben Stelle.
create or replace function public.bq_strike(p_pin text, p_code text, p_idx int) returns void
language plpgsql security definer set search_path = '' as $$
declare g quiz.games; old bigint; repl bigint[];
begin
  perform quiz._check_pin(p_pin);
  select * into g from quiz.games where code = p_code for update;
  if not found or g.phase not in ('question', 'reveal') or g.idx <> p_idx then return; end if;
  old := g.question_ids[g.idx + 1];
  repl := quiz._pick(g.question_ids, 1);
  update quiz.questions set active = false where id = old;
  delete from quiz.answers where game_id = g.id and idx = g.idx;
  update quiz.teams set ready_idx = -1 where game_id = g.id;
  if cardinality(repl) = 1 then
    update quiz.games set question_ids[g.idx + 1] = repl[1] where id = g.id;
  else
    update quiz.games set question_ids = array_remove(question_ids, old) where id = g.id returning * into g;
    if g.idx >= cardinality(g.question_ids) then
      update quiz.games set phase = 'final' where id = g.id;
      return;
    end if;
  end if;
  perform quiz._open(g.id, g.idx, interval '4 seconds');
end $$;

create or replace function public.bq_reset_played(p_pin text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform quiz._check_pin(p_pin);
  update quiz.questions set last_used_at = null where last_used_at is not null;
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
