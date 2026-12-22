-- 05_fix_bird_display_badge_check.sql
-- 756e8c5(04_add_bird_member.sql) 보완: 01에서 만든 messages_display_fields CHECK 제약이
--   sender_badge = public.muse_badge() 만 허용해 버드 노랭이([🐦 버드]) 게스트 글 INSERT 가
--   check violation(23514)으로 실패하던 문제를 수정한다.
-- 04 적용과 같은 트랜잭션에서 실행 완료(2026-12-23 04:09 KST). 단독 재실행도 멱등이다.
-- 검증: bird_norang 초대 토큰으로 guest_post_message() 를 롤백 트랜잭션에서 실행 →
--   ok=true, sender_badge=[🐦 버드], sender_id=bird_norang (메시지 미저장·턴 미소모 확인).

begin;

alter table public.messages drop constraint if exists messages_display_fields;
alter table public.messages
  add constraint messages_display_fields check (
    (guest_invite_id is null and sender_name is null and sender_badge is null)
    or (
      guest_invite_id is not null
      and sender_name is not null
      and sender_badge = public.guest_badge(sender_id)
    )
  );

commit;
