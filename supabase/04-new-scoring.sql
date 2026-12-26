-- On Target: the new Hit the Target scoring (exact 25, within 5 = 10, within 10 = 5, no minus points).
-- Paste all of this into Supabase > SQL Editor > New query, then press Run.
-- Safe to run more than once. Run it BEFORE the new site goes live.
--
-- What it does:
--   1. Adds fresh Hit the Target boards, 'daily_v2' and 'solo5_v2'. Old scores stay in the table
--      under 'daily' and 'solo5', untouched; the site just stops showing them.
--   2. Lets head-to-head records save how close each player was, so a match that's level on points
--      but won by being closer counts as a win, not a draw. Older results are unchanged.

-- 1. Fresh boards ---------------------------------------------------------------------------
alter table public.scores drop constraint if exists scores_game_check;
alter table public.scores add constraint scores_game_check
  check (game in ('daily', 'solo5', 'hl_easy', 'hl_hard', 'daily_v2', 'solo5_v2'));

create or replace function public.submit_score(p_game text, p_score int, p_day date default null, p_detail jsonb default '{}'::jsonb)
returns text
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  d date := coalesce(p_day, public.uk_today());
begin
  if uid is null then raise exception 'Sign in first.'; end if;
  if not exists (select 1 from profiles where id = uid) then raise exception 'Pick a username first.'; end if;
  if p_game not in ('daily', 'solo5', 'hl_easy', 'hl_hard', 'daily_v2', 'solo5_v2') then raise exception 'Unknown game.'; end if;
  -- Old boards (kept so an out-of-date page doesn't error): 5 rounds of -20..30.
  if p_game in ('daily', 'solo5') and (p_score < -100 or p_score > 150) then raise exception 'Score out of range.'; end if;
  -- New boards: 5 rounds of 0..25.
  if p_game in ('daily_v2', 'solo5_v2') and (p_score < 0 or p_score > 125) then raise exception 'Score out of range.'; end if;
  if p_game in ('hl_easy', 'hl_hard') and (p_score < 0 or p_score > 1000) then raise exception 'Score out of range.'; end if;
  if p_game in ('daily', 'daily_v2') then
    -- The daily is numbered by the player's own date, so allow a day either side for time zones.
    if d < public.uk_today() - 1 or d > public.uk_today() + 1 then raise exception 'That daily has closed.'; end if;
    insert into scores (user_id, game, day, score, detail) values (uid, p_game, d, p_score, p_detail)
      on conflict (user_id, game, day) do nothing;
  else
    d := public.uk_today();
    insert into scores (user_id, game, day, score, detail) values (uid, p_game, d, p_score, p_detail)
      on conflict (user_id, game, day) do update
        set score = excluded.score, detail = excluded.detail, created_at = now()
        where excluded.score > scores.score;
  end if;
  return 'ok';
end $$;
revoke all on function public.submit_score(text, int, date, jsonb) from public, anon;
grant execute on function public.submit_score(text, int, date, jsonb) to authenticated;

-- The all-time daily board adds up every daily score; that now applies to the new daily too.
create or replace function public.leaderboard(p_game text, p_period text, p_day date default null)
returns table (rank bigint, username text, badge text, score bigint, games bigint, is_me boolean)
language sql stable security definer set search_path = public as $$
  with rows as (
    select s.user_id,
           case when p_game in ('daily', 'daily_v2') and p_period = 'all' then sum(s.score) else max(s.score) end as score,
           count(*) as games,
           min(s.created_at) as first_at
    from scores s
    where s.game = p_game
      and (p_period = 'all' or s.day = coalesce(p_day, public.uk_today()))
    group by s.user_id
  ), ranked as (
    select rank() over (order by r.score desc) as rank, p.username, p.badge, r.score, r.games,
           (r.user_id = auth.uid()) as is_me,
           row_number() over (order by r.score desc, r.first_at) as pos
    from rows r join profiles p on p.id = r.user_id
  )
  select rank, username, badge, score, games, is_me from ranked
  where pos <= 50 or is_me
  order by pos
$$;
grant execute on function public.leaderboard(text, text, date) to anon, authenticated;

-- 2. Closeness in head-to-head records --------------------------------------------------------
alter table public.h2h_results add column if not exists my_far int;
alter table public.h2h_results add column if not exists opp_far int;

-- Same as before plus how many goals away each player was in total (the old six-input version stays).
create or replace function public.record_result(p_opp uuid, p_key text, p_kind text, p_my int, p_opp_pts int, p_rounds int,
                                                p_my_far int, p_opp_far int)
returns text
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'Sign in first.'; end if;
  if p_opp = uid then raise exception 'You can''t play yourself.'; end if;
  if not exists (select 1 from profiles where id = uid) or not exists (select 1 from profiles where id = p_opp) then
    raise exception 'Both players need an account.';
  end if;
  if p_rounds < 1 or p_rounds > 10 or abs(p_my) > 30 * p_rounds or abs(p_opp_pts) > 30 * p_rounds then
    raise exception 'Score out of range.';
  end if;
  if p_my_far < 0 or p_opp_far < 0 or p_my_far > 1000 * p_rounds or p_opp_far > 1000 * p_rounds then
    raise exception 'Score out of range.';
  end if;
  insert into h2h_results (user_id, opp_id, match_key, kind, my_pts, opp_pts, rounds, my_far, opp_far)
    values (uid, p_opp, p_key, p_kind, p_my, p_opp_pts, p_rounds, p_my_far, p_opp_far)
    on conflict (user_id, match_key) do nothing;
  return 'ok';
end $$;
revoke all on function public.record_result(uuid, text, text, int, int, int, int, int) from public, anon;
grant execute on function public.record_result(uuid, text, text, int, int, int, int, int) to authenticated;

-- Level on points: the closer player wins. Old results without closeness stay draws.
create or replace function public.my_rivals()
returns table (opp_id uuid, username text, badge text, played bigint, wins bigint, draws bigint, losses bigint,
               my_total bigint, opp_total bigint, last_played timestamptz)
language sql stable security definer set search_path = public as $$
  select r.opp_id, p.username, p.badge, count(*),
         count(*) filter (where r.my_pts > r.opp_pts or (r.my_pts = r.opp_pts and r.my_far < r.opp_far)),
         count(*) filter (where r.my_pts = r.opp_pts and r.my_far is not distinct from r.opp_far
                            or r.my_pts = r.opp_pts and (r.my_far is null or r.opp_far is null)),
         count(*) filter (where r.my_pts < r.opp_pts or (r.my_pts = r.opp_pts and r.my_far > r.opp_far)),
         sum(r.my_pts), sum(r.opp_pts), max(r.created_at)
  from h2h_results r join profiles p on p.id = r.opp_id
  where r.user_id = auth.uid()
  group by r.opp_id, p.username, p.badge
  order by max(r.created_at) desc
  limit 100
$$;
grant execute on function public.my_rivals() to authenticated;
