-- 포트핏 플러스 정기결제(구독) 표 — 토스페이먼츠 자동결제(빌링) 기준
-- ⚠️ 지금은 실행하지 않아도 돼요. 사업자등록 → 토스페이먼츠 가입·자동결제 계약이 끝난 뒤,
--    docs/결제_켜는_방법.md 순서대로 진행할 때 실행해요.
-- 사용법: Supabase → SQL Editor → New query에 이 파일 전체를 붙여 넣고 Run. 여러 번 실행해도 괜찮아요.

-- 구독 상태 (한 사람당 한 줄)
create table if not exists public.subscriptions (
  user_id uuid primary key references auth.users(id) on delete cascade,
  customer_key text not null unique,            -- 토스페이먼츠 구매자 키 (pf_ + 계정 번호)
  billing_key text,                             -- 카드 자동결제 키 — 서버만 읽음 (앱에서는 절대 안 보임)
  status text not null default 'none' check (status in ('none', 'active', 'canceled', 'past_due', 'ended')),
  plan text not null default 'plus_monthly',
  amount integer not null default 3000 check (amount > 0),
  current_period_end timestamptz,               -- 이번 결제로 쓸 수 있는 마지막 시각
  fail_count integer not null default 0,        -- 연속 결제 실패 횟수
  card_company text,
  card_number text,                             -- 가려진 카드번호(예: 4330****1234)만 저장
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- 결제 기록 (영수증·환불 확인용)
create table if not exists public.payments (
  order_id text primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  amount integer not null,
  status text not null,                         -- DONE / FAILED / CANCELED
  payment_key text,
  kind text not null default 'first',           -- first(첫 결제) / renew(매월)
  period_end timestamptz,
  receipt_url text,
  error text,
  created_at timestamptz not null default now()
);
create index if not exists payments_user_idx on public.payments (user_id, created_at desc);

alter table public.subscriptions enable row level security;
alter table public.payments enable row level security;

-- 앱(로그인한 본인)은 자기 구독 상태만, 그리고 카드 자동결제 키를 뺀 칸만 읽을 수 있어요. 쓰기는 서버(billing 함수)만.
revoke all on public.subscriptions from anon, authenticated;
grant select (user_id, status, plan, amount, current_period_end, card_company, card_number, created_at) on public.subscriptions to authenticated;
drop policy if exists "own subscription" on public.subscriptions;
create policy "own subscription" on public.subscriptions for select to authenticated using (user_id = auth.uid());

revoke all on public.payments from anon, authenticated;
grant select (order_id, amount, status, kind, period_end, receipt_url, created_at) on public.payments to authenticated;
drop policy if exists "own payments" on public.payments;
create policy "own payments" on public.payments for select to authenticated using (user_id = auth.uid());

-- 통계 화면용: 구독자 수·이번 달 매출 (통계 열쇠가 맞을 때만)
create or replace function public.portfit_billing(k text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not portfit_stats_ok(k) then raise exception 'denied' using errcode = '28000'; end if;
  return jsonb_build_object(
    'active', (select count(*) from subscriptions where status = 'active'),
    'canceled', (select count(*) from subscriptions where status = 'canceled' and current_period_end > now()),
    'past_due', (select count(*) from subscriptions where status = 'past_due'),
    'month_revenue', (select coalesce(sum(amount), 0) from payments where status = 'DONE' and created_at >= date_trunc('month', now())),
    'total_revenue', (select coalesce(sum(amount), 0) from payments where status = 'DONE'));
end $$;
revoke all on function public.portfit_billing(text) from public;
grant execute on function public.portfit_billing(text) to anon, authenticated;
