-- 포트핏 알림 4단계: 변동성 예보 알림(kind = 'vol')을 쓸 수 있게
-- Supabase SQL Editor에 붙여넣고 Run 한 번. 여러 번 실행해도 괜찮아요.
-- vol 규칙은 price 칸에 기준(%)을 저장해요. 예: 3 → 1개월 예상 변동성 손실이 3% 이상이면 알림.
alter table public.alert_rules drop constraint if exists alert_rules_kind_check;
alter table public.alert_rules add constraint alert_rules_kind_check check (kind in ('above', 'below', 'trail', 'vol'));
