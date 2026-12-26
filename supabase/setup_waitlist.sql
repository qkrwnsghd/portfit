-- 포트핏 플러스 "출시 알림 받기" 명단
-- 앱의 레버리지 → 관리 → 포트핏 플러스에서 이메일을 남기면 여기에 쌓여요.
-- · 누구나 '넣기'만 할 수 있고, 명단을 '읽는' 건 막혀 있어요(다른 사람 이메일이 보이지 않게).
-- · 통계 화면(stats/)에는 신청 '숫자'만 나와요(통계 열쇠가 맞을 때만).
-- · 출시 안내 메일을 보낸 뒤, 또는 본인이 요청하면 지워요(개인정보처리방침에 적어 둠).
-- 사용법: Supabase → SQL Editor → New query에 이 파일 전체를 붙여 넣고 Run. 여러 번 실행해도 괜찮아요.
-- (먼저 setup_stats.sql을 실행해 둔 상태여야 통계 숫자 함수가 동작해요.)

create table if not exists public.plus_waitlist (
  id bigint generated always as identity primary key,
  email text not null check (char_length(email) between 5 and 200 and email like '%_@_%._%'),
  consent boolean not null check (consent),
  user_id uuid,
  source text check (source is null or char_length(source) <= 40),
  created_at timestamptz not null default now()
);
create unique index if not exists plus_waitlist_email_uq on public.plus_waitlist (lower(email));

alter table public.plus_waitlist enable row level security;
drop policy if exists "waitlist insert" on public.plus_waitlist;
create policy "waitlist insert" on public.plus_waitlist for insert to anon, authenticated
  with check (consent and (user_id is null or user_id = auth.uid()));
revoke all on public.plus_waitlist from anon, authenticated;
grant insert (email, consent, user_id, source) on public.plus_waitlist to anon, authenticated;

-- 통계 화면용: 신청 숫자만
create or replace function public.portfit_waitlist(k text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not portfit_stats_ok(k) then raise exception 'denied' using errcode = '28000'; end if;
  return jsonb_build_object(
    'total', (select count(*) from plus_waitlist),
    'week', (select count(*) from plus_waitlist where created_at > now() - interval '7 days'),
    'members', (select count(*) from plus_waitlist where user_id is not null));
end $$;
revoke all on function public.portfit_waitlist(text) from public;
grant execute on function public.portfit_waitlist(text) to anon, authenticated;

-- 출시 메일을 보낼 때 명단 보기(Supabase SQL Editor에서만, 관리자 권한):
--   select email, created_at from plus_waitlist order by created_at;
-- 안내를 마친 뒤 지우기:
--   delete from plus_waitlist;
