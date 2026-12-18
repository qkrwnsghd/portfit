-- 포트핏 방문자 통계 (stats/ 화면용)
-- 방문 기록은 이미 있는 events 표에 'pv'(페이지를 열 때 한 번)로 쌓이고,
-- 이 SQL은 그걸 '열쇠를 가진 사람만' 모아서 볼 수 있게 하는 함수 3개와 작은 표 2개를 만들어요.
-- events 표의 기존 행은 바꾸지 않아요. 여러 번 실행해도 괜찮아요(열쇠만 하나씩 늘어남).
--
-- 쓰는 법: stats/ 화면의 '복사하기' 단추가 열쇠 지문을 채운 SQL을 복사해 줘요.
--         Supabase → SQL Editor에 붙여 넣고 Run.
-- 없애는 법은 README의 '방문자 통계' 칸에 있어요.

-- 열쇠(원문은 저장하지 않고 SHA-256 지문만), 통계에서 뺄 기기(운영자 본인 휴대폰·PC)
create table if not exists public.stats_keys (
  hash text primary key check (char_length(hash) = 64),
  created_at timestamptz not null default now()
);
create table if not exists public.stats_exclude (
  anon_id text primary key check (char_length(anon_id) <= 64),
  hide boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.stats_keys enable row level security;      -- 정책이 없으니 앱(공개 키)에서는 읽기·쓰기 모두 불가
alter table public.stats_exclude enable row level security;
revoke all on public.stats_keys, public.stats_exclude from anon, authenticated;

create index if not exists events_event_created_idx on public.events (event, created_at);
create index if not exists events_anon_idx on public.events (anon_id);

insert into public.stats_keys (hash) values ('__KEY_HASH__') on conflict do nothing;

-- 열쇠 확인 (밖에서는 직접 못 부름)
create or replace function public.portfit_stats_ok(k text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from stats_keys where hash = encode(sha256(convert_to(coalesce(k, ''), 'UTF8')), 'hex'));
$$;
revoke all on function public.portfit_stats_ok(text) from public, anon, authenticated;

-- 이 기기를 통계에서 빼기 / 다시 넣기
create or replace function public.portfit_stats_me(k text, me text, hide boolean) returns boolean
language plpgsql volatile security definer set search_path = public as $$
begin
  if not portfit_stats_ok(k) then raise exception 'denied' using errcode = '28000'; end if;
  if me is null or char_length(me) > 64 then return false; end if;
  insert into stats_exclude as x (anon_id, hide) values (me, coalesce(hide, true))
  on conflict (anon_id) do update set hide = excluded.hide;
  return coalesce(hide, true);
end $$;

-- 통계 한 번에 계산 (한국 시간 기준, 최근 days일 + 바로 전 같은 기간 비교)
create or replace function public.portfit_stats(k text, days int default 30, me text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  n int := least(greatest(coalesce(days, 30), 1), 400);
  tz constant text := 'Asia/Seoul';
  d1 date := (now() at time zone tz)::date;          -- 오늘
  d0 date := d1 - (n - 1);                            -- 기간 첫날
  p0 date := d0 - n;                                  -- 비교 기간 첫날
  t0 timestamptz := d0::timestamp at time zone tz;
  pt0 timestamptz := p0::timestamp at time zone tz;
  res jsonb;
begin
  if not portfit_stats_ok(k) then raise exception 'denied' using errcode = '28000'; end if;

  with raw as (
    select e.id, e.created_at, (e.created_at at time zone tz) lt, e.anon_id a, e.event ev, e.meta m
    from events e
    where e.created_at >= pt0 and not exists (select 1 from stats_exclude x where x.anon_id = e.anon_id and x.hide)
  ),
  hits as (   -- 방문: 페이지 열기(pv) + 앱의 하루 첫 방문(visit, 예전 기록 포함)
    select id, created_at, lt, lt::date d, a, ev, m,
      case when ev = 'pv' then coalesce(nullif(m->>'p', ''), '/') else '/' end p,
      case when ev = 'pv' then m->>'m' = '1' else m->>'mobile' = 'true' end mob,
      case when ev = 'pv' then m->>'sa' = '1' else m->>'standalone' = 'true' end sa
    from raw where ev in ('pv', 'visit')
  ),
  cur as (select * from hits where d >= d0),
  prv as (select * from hits where d < d0),
  pv as (select * from cur where ev = 'pv'),
  ppl as (select anon_id a, min(created_at) f from events where anon_id in (select distinct a from cur) group by anon_id),
  entry as (  -- 사람·날짜별 첫 페이지 = 유입 경로
    select distinct on (a, d) a, d, m, sa from pv order by a, d, created_at, id
  ),
  dev as (    -- 사람별 마지막 기기
    select distinct on (a) a, mob, sa, m->>'os' os, m->>'b' b from cur order by a, (ev = 'pv') desc, created_at desc
  ),
  syms as (
    select a, upper(substring(p from '^/etf/([^/]+)/?$')) s from pv where p like '/etf/%'
    union all
    select a, upper(m->>'s') from raw
    where created_at >= t0 and ev in ('rep_open', 'rep_sym', 'rep_mine', 'rep_share', 'wx_open', 'demo', 'rec_loss') and coalesce(m->>'s', '') <> ''
  )
  select jsonb_build_object(
    'asof', now(),
    'tz', tz,
    'days', n,
    'from', d0, 'to', d1,
    'kpi', jsonb_build_object(
      'visitors', (select count(distinct a) from cur),
      'views', (select count(*) from pv),
      'p_visitors', (select count(distinct a) from prv),
      'p_views', (select count(*) from prv where ev = 'pv'),
      'new', (select count(*) from ppl where f >= t0),
      'returning', (select count(*) from ppl where f < t0),
      'live', (select count(distinct a) from raw where created_at > now() - interval '30 minutes'),
      'installed', (select count(distinct a) from cur where sa)
    ),
    'daily', (
      select coalesce(jsonb_agg(jsonb_build_array(g.d::date, coalesce(c.v, 0), coalesce(c.pv, 0), coalesce(c.nw, 0)) order by g.d), '[]')
      from generate_series(d0, d1, interval '1 day') g(d)
      left join (
        select cur.d, count(distinct cur.a) v, count(*) filter (where ev = 'pv') pv,
               count(distinct cur.a) filter (where ppl.f >= (cur.d::timestamp at time zone tz)) nw
        from cur left join ppl using (a) group by cur.d
      ) c on c.d = g.d::date
    ),
    'pages', (
      select coalesce(jsonb_agg(jsonb_build_array(p, v, u) order by v desc, p), '[]') from (
        select p, count(*) v, count(distinct a) u from pv group by p order by count(*) desc, p limit 60
      ) t
    ),
    'sources', (
      select coalesce(jsonb_agg(jsonb_build_array(r, ia, u, sa, c) order by c desc), '[]') from (
        select coalesce(m->>'r', '') r, coalesce(m->>'ia', '') ia, coalesce(m->>'u', '') u, sa, count(*) c
        from entry group by 1, 2, 3, 4 order by count(*) desc limit 80
      ) t
    ),
    'device', jsonb_build_object(
      'mobile', (select count(*) from dev where mob),
      'desktop', (select count(*) from dev where not mob),
      'installed', (select count(*) from dev where sa),
      'os', (select coalesce(jsonb_object_agg(o, c), '{}') from (select coalesce(os, '?') o, count(*) c from dev group by 1) t),
      'browser', (select coalesce(jsonb_object_agg(o, c), '{}') from (select coalesce(b, '?') o, count(*) c from dev group by 1) t)
    ),
    'hours', (   -- [요일(1=월), 시, 방문 수]
      select coalesce(jsonb_agg(jsonb_build_array(w, h, c)), '[]') from (
        select extract(isodow from lt)::int w, extract(hour from lt)::int h, count(*) c from cur group by 1, 2
      ) t
    ),
    'features', (
      select coalesce(jsonb_agg(jsonb_build_array(ev, c, u) order by c desc), '[]') from (
        select ev, count(*) c, count(distinct a) u from raw
        where created_at >= t0 and ev not in ('pv', 'visit') group by ev order by count(*) desc limit 60
      ) t
    ),
    'etfs', (
      select coalesce(jsonb_agg(jsonb_build_array(s, u) order by u desc, s), '[]') from (
        select s, count(distinct a) u from syms where s ~ '^[A-Z0-9]{2,8}$' group by s order by count(distinct a) desc, s limit 20
      ) t
    ),
    'since', jsonb_build_object(
      'pv', (select min(created_at) from events where event = 'pv'),
      'events', (select min(created_at) from events)
    ),
    'me', jsonb_build_object(
      'excluded', me is not null and exists (select 1 from stats_exclude x where x.anon_id = me and x.hide),
      'devices', (select count(*) from stats_exclude x where x.hide)
    )
  ) into res;
  return res;
end $$;

revoke all on function public.portfit_stats(text, int, text) from public;
revoke all on function public.portfit_stats_me(text, text, boolean) from public;
grant execute on function public.portfit_stats(text, int, text) to anon, authenticated;
grant execute on function public.portfit_stats_me(text, text, boolean) to anon, authenticated;
