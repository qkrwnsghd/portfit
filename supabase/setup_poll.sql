-- 포트핏 플러스 설문 결과 (stats/ 화면의 "플러스 이용 의향" 칸)
-- 앱에서 "정식 출시 때 플러스가 월 3,000원이라면 쓰실 건가요?"에 답하면 events 표에 event='plus_poll', meta.a='쓸게요|고민돼요|안 쓸래요'로 쌓여요.
-- 이 함수는 통계 열쇠가 맞을 때만, 한 사람(익명 번호)의 마지막 답만 세어서 돌려줘요. 개인을 알아볼 수 있는 정보는 돌려주지 않아요.
-- Supabase → SQL Editor에 이 파일 내용을 통째로 붙여 넣고 Run을 누르면 돼요. 여러 번 실행해도 괜찮아요.
-- (먼저 setup_stats.sql을 실행해 둔 상태여야 해요.)

create or replace function public.portfit_poll(k text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not portfit_stats_ok(k) then raise exception 'denied' using errcode = '28000'; end if;
  return jsonb_build_object('answers', coalesce((
    select jsonb_agg(jsonb_build_object('a', a, 'n', n) order by n desc)
    from (
      select a, count(*)::int n from (
        select distinct on (e.anon_id) e.meta->>'a' as a
        from events e
        where e.event = 'plus_poll'
          and e.meta->>'a' in ('쓸게요', '고민돼요', '안 쓸래요')
          and not exists (select 1 from stats_exclude x where x.anon_id = e.anon_id and x.hide)
        order by e.anon_id, e.created_at desc
      ) last group by a
    ) t
  ), '[]'::jsonb));
end $$;

revoke all on function public.portfit_poll(text) from public;
grant execute on function public.portfit_poll(text) to anon, authenticated;
