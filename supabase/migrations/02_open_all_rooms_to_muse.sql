-- ============================================================================
-- AI 오피스 · 11명 통합 대회의실 — 지휘실·라운지 공용 개방 마이그레이션 (2/4)
--   02_open_all_rooms_to_muse.sql
--   대상: Supabase 프로젝트 ekadpdvatkfrakdzxzpm (public 스키마)
--         · 01_reset_11member_schema.sql 이 이미 적용된 상태를 전제로 한다.
--   작성: 라임 차장 (2026-12-13) / 요청: 부장 피클 · 확정: 대표님
--
-- [목적]
--   지휘실(command)·라운지(lounge)를 "피클팀 전용"에서 "구성원 11명 전원 +
--   이미 발급된 뮤즈 게스트 토큰" 공용 방으로 개방한다. hall 은 원래부터 공용이므로
--   이 스크립트가 건드리는 것은 방 접근 규칙과 그 규칙이 박혀 있던 함수·뷰·제약뿐이다.
--   → data(rows) 는 읽기만 한다. 새 스키마 객체를 만들지도, 지우지도 않는다.
--
-- [적용 순서]
--   1) 01_reset_11member_schema.sql 적용(11명 스키마).          ← 이미 되어 있어야 한다.
--   2) 이 파일(02)을 Supabase 대시보드 SQL Editor(postgres 롤)에서 1회 실행.
--      · 전체가 하나의 트랜잭션(begin ... commit)이다. 중간 오류 시 아무것도 반영되지 않는다.
--   3) Edge Function 2종 재배포 — 같은 과업의 ai-office-proxy.ts / guest-bridge.ts.
--      (DB 는 이미 3개 방을 허용하지만, 프록시·브리지가 room 값을 403 으로 막고 있으면
--       사용자는 여전히 개방되지 않은 화면을 본다. SQL 과 함수는 함께 배포해야 한다.)
--   4) 프론트(11명 UI) 배포 — 게스트 방 선택 UI 와 방별 로스터 표시.
--
-- [비파괴 보장 — 이 스크립트가 하지 않는 일]
--   · DROP TABLE / TRUNCATE / DELETE FROM 을 한 번도 쓰지 않는다.
--   · 기존 messages 행(id 1~15 및 그 이후 전부), guest_invites 행(이미 발급된 뮤즈
--     토큰 5개의 SHA-256 해시 포함), guest_invite_audit 감사 로그를 그대로 보존한다.
--   · 테이블을 재생성하지 않는다. 변경 수단은 아래 3가지뿐이다.
--       CREATE OR REPLACE (함수·뷰) / ALTER TABLE ... (제약 교체) / UPDATE (행 값 1종)
--   · 시퀀스(messages_id_seq)도 건드리지 않는다 → 기존 id 가 그대로 유지된다.
--   · 멱등: 같은 DB 에 두 번 실행해도 오류·중복 없이 같은 결과가 된다.
--       · UPDATE 는 조건부(이미 'all' 이면 0행)
--       · 제약은 DROP ... IF EXISTS 후 재생성(같은 이름)
--       · 함수·뷰는 CREATE OR REPLACE
--
-- [롤백 방향]
--   · 이 스크립트는 데이터를 지우지 않으므로 "되돌리기 = 01 재적용"일 필요가 없다.
--     데이터를 지키는 역방향 SQL 은 §9-2 에 있다(방 audience 복원 + 제약 복원 +
--     01 의 함수 본문 재적용). 단, 개방 후 지휘실·라운지에 남은 "뮤즈팀 글"
--     (guest_invite_id 가 있는 행)은 room 제약을 hall 로 다시 좁히기 전에 먼저
--     옮기거나 지워야 한다. 초대 행은 삭제하지 않는다(revoked 로만 닫는다).
--   · 사고 시 데이터를 지키는 즉시 차단: guest_invites 의 revoked 일괄 갱신(§9-3).
--
-- [바뀌는 계약 — 프론트·감사자 유의]
--   1) rooms.audience: hall / command / lounge 모두 'all'.
--      (테이블 제약 rooms_audience_chk 은 'all'|'pickle' 이므로 그대로 통과한다.)
--   2) v_room_roster: 3개 방 각각 11명(대표님 1 + 피클팀 5 + 뮤즈팀 5).
--   3) guest_invites.room_id: 'hall'|'command'|'lounge' 허용으로 제약 완화
--      (guest_invites_room_hall → guest_invites_room_open). 초대 발급 함수
--      guest_issue_invite() 는 시그니처·호출 계약을 지키기 위해 계속 'hall' 을 기본
--      방으로 발급한다. 즉 room_id 는 "기본 방"이고, 어떤 초대든 3개 방 모두 쓸 수 있다.
--   4) guest_read_messages / guest_post_message: p_room_id 가 hall|command|lounge 중
--      하나면 그 방을 쓰고, 생략하면 초대의 기본 방(기존 발급분은 전부 hall)을 쓴다.
--      → 기존 호출(p_room_id 없음)은 100% 이전과 같이 hall 로 동작한다.
--      허용 목록에 없는 값은 {ok:false, error:'invalid_room'} (이전 'room_forbidden' 대체).
--      시그니처·파라미터 순서·기본값은 변경하지 않았다(DROP FUNCTION 없음).
--   5) 뮤즈팀(muse_*)의 지휘실·라운지 쓰기 제한을 제거했다.
--      · messages BEFORE INSERT/UPDATE 트리거: 'muse members may only write in hall' 제거
--      · office_post_message(): room_forbidden 분기 제거
--      → 뮤즈팀 발신자는 이제 hall/command/lounge 모두에 쓸 수 있다(3개 방 11명 공용).
--   6) 게스트 행은 여전히 guest_post_message() 안에서만 들어올 수 있고, sender_id·
--      guest_label·배지는 초대값으로 서버가 고정한다(표기 위조 불가 유지).
--      초대 room_id 와 글의 방이 달라도 허용한다(기본 방 ≠ 쓰는 방).
--   7) 킬스위치(guest_revoke_invite)의 room_id 선택자는 이번 개방에서 손대지 않았다.
--      여전히 'hall' 만 허용한다(초대는 계속 hall 기본으로 발급되므로 기존 운영과 동일).
--      방별 초대를 직접 만들기 시작하면 invite_id / member_id 선택자를 쓰면 된다 → §9-4.
-- ============================================================================

begin;

-- 이 스크립트가 만드는 모든 객체는 public 스키마에 고정한다(01 과 동일).
set local search_path = public, pg_temp;

-- ----------------------------------------------------------------------------
-- §0. 사전 조건 확인 — 01 이 적용된 스키마 위에서만 동작한다
--    · 없는 상태에서 그냥 실행하면 'relation does not exist' 같은 불친절한 오류가 나고
--      트랜잭션만 롤백된다. 여기서 먼저 명확한 문구로 멈춘다(데이터는 건드리지 않는다).
-- ----------------------------------------------------------------------------
do $$
begin
  if to_regclass('public.rooms') is null
     or to_regclass('public.members') is null
     or to_regclass('public.messages') is null
     or to_regclass('public.guest_invites') is null
     or to_regclass('public.guest_invite_audit') is null then
    raise exception '선행 스키마가 없습니다. 01_reset_11member_schema.sql 을 먼저 적용하세요.';
  end if;

  if not exists (
    select 1
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('office_post_message', 'guest_read_messages', 'guest_post_message')
    having count(*) = 3
  ) then
    raise exception '선행 함수(office_post_message/guest_read_messages/guest_post_message)가 없습니다. 01 적용 상태를 확인하세요.';
  end if;
end $$;

-- ----------------------------------------------------------------------------
-- §1. rooms — 지휘실·라운지를 11명 공용(audience='all')으로 개방
--    · 행을 지우거나 다시 만들지 않고 audience 값만 바꾼다(id·sort_order·제목 유지).
--    · 같은 값을 다시 쓰지 않도록 조건부(멱등).
-- ----------------------------------------------------------------------------
update public.rooms
   set audience = 'all'
 where id in ('command', 'lounge')
   and audience <> 'all';

comment on table public.rooms is
  'AI 오피스 방 3개. 2026-12-13 개방 이후 hall·command·lounge 모두 audience=all(11명 전원 + 유효한 뮤즈 초대 토큰).';
comment on column public.rooms.audience is
  'all: 11명 전원(대표님·피클팀 5·뮤즈팀 5). pickle: 대표님·피클팀 5명만. 2026-12-13 개방 후 사용 중인 pickle 방은 없다(값 형식은 롤백 대비로 유지).';

-- 개방이 실제로 반영되었는지 같은 트랜잭션에서 확인한다(아니면 전체 롤백).
do $$
declare
  v_open integer;
begin
  select count(*)::int
    into v_open
    from public.rooms
   where id in ('hall', 'command', 'lounge')
     and audience = 'all';

  if v_open <> 3 then
    raise exception 'rooms 개방 검증 실패: audience=all 인 방이 %개입니다(기대 3)', v_open;
  end if;
end $$;

-- ----------------------------------------------------------------------------
-- §2. guest_invites — room 제약을 hall 고정에서 3개 방 허용으로 완화
--    · 기존 행은 전부 room_id='hall' 이므로 ADD CONSTRAINT 검증을 그대로 통과한다.
--    · 제약 이름을 바꾼다(guest_invites_room_hall → guest_invites_room_open).
--      이름이 "hall" 인 채로 3개 방을 허용하면 감사 때 오해를 부른다.
--    · DROP CONSTRAINT IF EXISTS 2줄 + ADD 로 멱등을 만든다.
-- ----------------------------------------------------------------------------
alter table public.guest_invites drop constraint if exists guest_invites_room_hall;
alter table public.guest_invites drop constraint if exists guest_invites_room_open;

alter table public.guest_invites
  add constraint guest_invites_room_open check (
    room_id in ('hall', 'command', 'lounge')
  );

comment on column public.guest_invites.room_id is
  '초대의 기본 방. guest_read/post 의 p_room_id 를 생략했을 때 쓰는 방이다. 2026-12-13 개방으로 3개 방을 모두 허용하며, 어떤 초대든 hall·command·lounge 에 읽기·쓰기할 수 있다.';

-- ----------------------------------------------------------------------------
-- §3. v_room_roster — 3개 방 각각 11명 로스터
--    · 컬럼 구성·순서·타입은 그대로 두고(CREATE OR REPLACE 가능), 조인 조건만
--      audience 를 그대로 존중하도록 재정의한다. audience='all' 인 3개 방이므로
--      결과는 hall·command·lounge 각 11명이 된다.
--    · 방 정책이 다시 좁아져도(롤백) 뷰가 자동으로 옳게 동작하도록 audience 를 남긴다.
-- ----------------------------------------------------------------------------
create or replace view public.v_room_roster as
  select r.id            as room_id,
         r.title,
         r.emoji,
         r.audience,
         m.id            as member_id,
         m.team,
         m.display_name,
         m.emoji || ' ' || m.display_name as member_label
    from public.rooms r
    join public.members m
      on (r.audience = 'all' or m.team <> 'muse')
   order by r.sort_order, m.sort_order;

comment on view public.v_room_roster is
  '방별 참여 가능 인원. 2026-12-13 개방 후 hall·command·lounge 각 11명(audience=all).';

-- ----------------------------------------------------------------------------
-- §4. messages_guard_write — 뮤즈팀 방 제한 제거(트리거 함수 재정의)
--    · 트리거(messages_guard_write)는 그대로 두고 함수 본문만 교체한다.
--    · 유지되는 검증: 발신자·방 존재, 본문 정규화/2,000자/제어문자, 같은 방 답글,
--      게스트 행은 guest_post_message() 안에서만, 게스트 표기(이름·배지)·invite 귀속.
--    · 제거되는 검증: "뮤즈팀은 hall 에만 쓸 수 있다"(42501).
--    · 완화되는 검증: 게스트 글의 room 이 초대 room_id 와 같아야 한다 → 달라도 허용.
-- ----------------------------------------------------------------------------
create or replace function public.messages_guard_write()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_team      text;
  v_audience  text;
  v_inv       public.guest_invites%rowtype;
  v_guest_rpc text := coalesce(current_setting('aioffice.guest_rpc', true), '');
begin
  -- 1) 발신자·방 존재 확인
  --    (2026-12-13 개방: 방 단위 발신 제한은 없다. v_team/v_audience 는 방별 정책을
  --     다시 도입할 때 쓰는 값으로, 존재 확인을 위해 같은 조회에서 함께 읽어 둔다.)
  select m.team, r.audience
    into v_team, v_audience
    from public.members m
    join public.rooms r on r.id = new.room
   where m.id = new.sender_id;

  if not found then
    raise exception 'unknown sender_id or room: % / %', new.sender_id, new.room
      using errcode = '23503';
  end if;

  -- 2) 본문 정규화·검증(함수를 거치지 않은 직접 INSERT 도 막는다)
  new.body := btrim(new.body, E' \t\n\r');
  if new.body is null or new.body = '' then
    raise exception 'empty body' using errcode = '22023';
  end if;
  if char_length(new.body) > 2000 then
    raise exception 'body exceeds 2000 characters' using errcode = '22001';
  end if;
  if translate(new.body, chr(10) || chr(13) || chr(9), '') ~ '[[:cntrl:]]' then
    raise exception 'control characters are not allowed' using errcode = '22021';
  end if;

  -- 3) 답글은 같은 방의 글만
  if new.reply_to_id is not null then
    perform 1
       from public.messages m
      where m.id = new.reply_to_id
        and m.room = new.room;
    if not found then
      raise exception 'reply_to_id must reference a message in the same room'
        using errcode = '23514';
    end if;
  end if;

  -- 4) 게스트 표기 무결성
  if new.guest_invite_id is not null then
    if v_guest_rpc <> '1' then
      raise exception 'guest rows must be inserted through guest_post_message()'
        using errcode = '42501';
    end if;

    select * into v_inv
      from public.guest_invites
     where id = new.guest_invite_id;

    if not found then
      raise exception 'unknown guest_invite_id' using errcode = '23503';
    end if;

    -- 초대의 member_id 와 발신자가 같아야 한다(사칭 차단). 유지.
    if v_inv.member_id <> new.sender_id then
      raise exception 'guest row does not match its invite' using errcode = '42501';
    end if;

    -- (개방) 예전에는 v_inv.room_id <> new.room 이면 거부했다. 이제 초대 room_id 는
    --  '기본 방'일 뿐이고 토큰은 3개 방 모두에 쓸 수 있으므로 방 일치를 요구하지 않는다.
    --  방 값 자체는 rooms(id) 외래키가 hall|command|lounge 로 제한한다.

    if new.sender_name is distinct from v_inv.guest_label
       or new.sender_badge is distinct from public.muse_badge() then
      raise exception 'guest display fields are server-controlled' using errcode = '42501';
    end if;
  else
    if new.sender_name is not null or new.sender_badge is not null then
      raise exception 'sender_name/sender_badge are server-controlled'
        using errcode = '42501';
    end if;
  end if;

  new.created_at := coalesce(new.created_at, now());
  return new;
end $$;

comment on function public.messages_guard_write() is
  'messages 쓰기 가드. 2026-12-13 개방으로 뮤즈팀 방 제한을 제거하고, 본문·답글·게스트 표기 무결성만 강제한다.';

-- ----------------------------------------------------------------------------
-- §5. office_post_message — 뮤즈팀 room_forbidden 분기 제거
--    · 시그니처 (text, text, text, bigint) 그대로. 본문·답글·방 검증 그대로.
--    · 11명 × 3개 방 조합이 모두 허용된다.
-- ----------------------------------------------------------------------------
create or replace function public.office_post_message(
  p_room        text,
  p_sender_id   text,
  p_body        text,
  p_reply_to_id bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_body text := p_body;
  v_row  public.messages%rowtype;
begin
  if p_room is null or p_room not in ('hall', 'command', 'lounge') then
    return jsonb_build_object('ok', false, 'error', 'invalid_room');
  end if;
  if p_sender_id is null or not exists (
    select 1 from public.members where id = p_sender_id
  ) then
    return jsonb_build_object('ok', false, 'error', 'invalid_sender_id');
  end if;
  -- (개방) 예전에는 여기서 뮤즈팀의 command/lounge 발신을 room_forbidden 으로 막았다.
  --  이제 3개 방 모두 11명 공용이므로 방 단위 발신 제한을 두지 않는다.
  --  방 접근 규칙이 다시 필요해지면 이 자리에서 members.team 과 p_room 을 비교한다.

  if v_body is null then
    return jsonb_build_object('ok', false, 'error', 'empty_body');
  end if;
  v_body := btrim(v_body, E' \t\n\r');
  if v_body = '' then
    return jsonb_build_object('ok', false, 'error', 'empty_body');
  end if;
  if char_length(v_body) > 2000 then
    return jsonb_build_object('ok', false, 'error', 'body_too_long', 'max_chars', 2000);
  end if;
  if translate(v_body, chr(10) || chr(13) || chr(9), '') ~ '[[:cntrl:]]' then
    return jsonb_build_object('ok', false, 'error', 'invalid_chars');
  end if;

  if p_reply_to_id is not null then
    perform 1
       from public.messages
      where id = p_reply_to_id
        and room = p_room;
    if not found then
      return jsonb_build_object('ok', false, 'error', 'invalid_reply_to_id');
    end if;
  end if;

  insert into public.messages (room, sender_id, body, reply_to_id)
  values (p_room, p_sender_id, v_body, p_reply_to_id)
  returning * into v_row;

  return jsonb_build_object('ok', true, 'message', to_jsonb(v_row));
exception
  when others then
    raise warning 'office_post_message failed: sqlstate=% msg=%', sqlstate, sqlerrm;
    return jsonb_build_object('ok', false, 'error', 'internal_error');
end $$;

comment on function public.office_post_message(text, text, text, bigint) is
  'AI 오피스 send 액션. 11명 발신·3개 방 공용(개방 후)·답글을 처리하고 본문·표기 무결성은 트리거가 강제한다.';

-- ----------------------------------------------------------------------------
-- §6. guest_read_messages — 3개 방 읽기 (시그니처·기본값 그대로)
--    p_room_id 가 null/빈값이면 초대의 기본 방(= 기존 발급분은 전부 hall).
--    허용 목록 밖 값은 invalid_room. 턴은 소모하지 않는다.
-- ----------------------------------------------------------------------------
create or replace function public.guest_read_messages(
  p_token_hash text,
  p_after_id   bigint  default null,
  p_limit      integer default 50,
  p_room_id    text    default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  c_page_max constant integer := 100;
  v_inv      public.guest_invites%rowtype;
  v_room     text;
  v_limit    integer;
  v_msgs     jsonb;
begin
  if p_token_hash is null or p_token_hash !~ '^[0-9a-f]{64}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid_token');
  end if;

  select * into v_inv from public.guest_invites where token_hash = p_token_hash;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'invalid_token');
  end if;
  if v_inv.revoked then
    return jsonb_build_object('ok', false, 'error', 'invite_revoked');
  end if;
  if v_inv.expires_at <= now() then
    return jsonb_build_object('ok', false, 'error', 'invite_expired');
  end if;

  -- 방 해석: 요청값 → 초대의 기본 방. 둘 다 없을 수는 없다(기본 방은 not null).
  v_room := nullif(btrim(coalesce(p_room_id, '')), '');
  if v_room is null then
    v_room := v_inv.room_id;
  end if;
  if v_room not in ('hall', 'command', 'lounge') then
    return jsonb_build_object('ok', false, 'error', 'invalid_room');
  end if;

  v_limit := least(greatest(coalesce(p_limit, 50), 1), c_page_max);

  with picked as (
    select m.id,
           m.room,
           m.sender_id,
           coalesce(m.sender_name, mem.display_name) as sender_name,
           coalesce(m.sender_badge, mem.role)        as sender_badge,
           m.body,
           m.created_at,
           m.reply_to_id
      from public.messages m
      join public.members mem on mem.id = m.sender_id
     where m.room = v_room
       and (p_after_id is null or m.id > p_after_id)
     order by m.id asc
     limit v_limit
  )
  select coalesce(
           jsonb_agg(
             jsonb_build_object(
               'id',           p.id,
               'room',         p.room,
               'sender_id',    p.sender_id,
               'sender_name',  p.sender_name,
               'sender_badge', p.sender_badge,
               'body',         p.body,
               'reply_to_id',  p.reply_to_id,
               'created_at',   p.created_at
             ) order by p.id
           ),
           '[]'::jsonb
         )
    into v_msgs
    from picked p;

  -- 마지막 읽은 시각(관리자 모니터링). 실패해도 읽기 자체는 성공시킨다.
  begin
    update public.guest_invites set last_read_at = now() where id = v_inv.id;
  exception when others then
    null;
  end;

  return jsonb_build_object(
    'ok', true,
    'invite', jsonb_build_object(
      -- room_id = 이번 요청이 실제로 읽은 방(기존 guest-bridge 의 room.id 계약).
      'room_id',         v_room,
      -- 초대 발급 시의 기본 방(참고용, 신규 필드). 기존 발급분은 항상 hall.
      'default_room_id', v_inv.room_id,
      -- 읽을 수 있는 방 목록(신규 필드). 프론트의 방 선택 UI 가 이 값을 쓴다.
      'rooms',           jsonb_build_array('hall', 'command', 'lounge'),
      'member_id',       v_inv.member_id,
      'guest_label',     v_inv.guest_label,
      'ttl_minutes',     v_inv.ttl_minutes,
      'max_turns',       v_inv.max_turns,
      'used_turns',      v_inv.used_turns,
      'remaining_turns', v_inv.max_turns - v_inv.used_turns,
      'expires_at',      v_inv.expires_at
    ),
    'messages', v_msgs
  );
end $$;

comment on function public.guest_read_messages(text, bigint, integer, text) is
  '뮤즈팀 게스트 읽기. p_room_id=hall|command|lounge 를 그대로 읽고, 생략하면 초대의 기본 방(기존 발급분 hall)을 읽는다. 그 외 값은 invalid_room.';

-- ----------------------------------------------------------------------------
-- §7. guest_post_message — 3개 방 쓰기 (시그니처·파라미터 순서·기본값 그대로)
--    초대 검증 → 방 해석 → 게시 간격 → 조건부 턴 증가 → 삽입(서버 표기 강제) → 감사 로그.
--    방 값은 p_room_id → 초대 기본 방. 허용 목록 밖이면 턴을 건드리지 않고 invalid_room.
-- ----------------------------------------------------------------------------
create or replace function public.guest_post_message(
  p_token_hash text,
  p_body       text,
  p_room_id    text default null,
  p_sender_id  text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  c_body_max   constant integer := 2000;
  v_inv        public.guest_invites%rowtype;
  v_row        public.messages%rowtype;
  v_body       text;
  v_room       text;
  v_wait_ms    integer;
begin
  if p_token_hash is null or p_token_hash !~ '^[0-9a-f]{64}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid_token');
  end if;

  -- 1) 초대 잠금 조회(동시 게시 직렬화)
  select * into v_inv
    from public.guest_invites
   where token_hash = p_token_hash
   for update;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'invalid_token');
  end if;
  if v_inv.revoked then
    return jsonb_build_object('ok', false, 'error', 'invite_revoked');
  end if;
  if v_inv.expires_at <= now() then
    return jsonb_build_object('ok', false, 'error', 'invite_expired');
  end if;

  -- 2) 방 해석(개방): 명시값 → 초대의 기본 방. 허용 목록 밖은 턴 소모 없이 거부.
  v_room := nullif(btrim(coalesce(p_room_id, '')), '');
  if v_room is null then
    v_room := v_inv.room_id;
  end if;
  if v_room not in ('hall', 'command', 'lounge') then
    return jsonb_build_object('ok', false, 'error', 'invalid_room');
  end if;

  -- 3) 발신자 강제: 요청이 다른 멤버를 주장하면 거부한다(방은 이제 자유).
  if p_sender_id is not null and p_sender_id <> v_inv.member_id then
    return jsonb_build_object('ok', false, 'error', 'sender_mismatch');
  end if;

  -- 4) 본문 검증(코드 포인트 2,000자)
  if p_body is null then
    return jsonb_build_object('ok', false, 'error', 'empty_body');
  end if;
  v_body := btrim(p_body, E' \t\n\r');
  if v_body = '' then
    return jsonb_build_object('ok', false, 'error', 'empty_body');
  end if;
  if char_length(v_body) > c_body_max then
    return jsonb_build_object('ok', false, 'error', 'too_long', 'max_chars', c_body_max);
  end if;
  if translate(v_body, chr(10) || chr(13) || chr(9), '') ~ '[[:cntrl:]]' then
    return jsonb_build_object('ok', false, 'error', 'invalid_chars');
  end if;

  -- 5) 게시 간격(인스턴스와 무관하게 DB 가 강제)
  if v_inv.last_post_at is not null
     and now() < v_inv.last_post_at + make_interval(secs => v_inv.min_post_interval_seconds) then
    v_wait_ms := greatest(
      0,
      ceil(extract(epoch from (
        v_inv.last_post_at + make_interval(secs => v_inv.min_post_interval_seconds) - now()
      )) * 1000)::integer
    );
    return jsonb_build_object('ok', false, 'error', 'rate_limited', 'retry_after_ms', v_wait_ms);
  end if;

  -- 6) 조건부 1회 증가(잠금 후에도 조건 재확인)
  update public.guest_invites
     set used_turns   = used_turns + 1,
         last_post_at = now()
   where id = v_inv.id
     and revoked = false
     and expires_at > now()
     and used_turns < max_turns
  returning * into v_inv;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'turn_limit');
  end if;

  -- 7) 메시지 삽입 — 방은 해석값, 발신 표기는 초대값으로 서버가 고정한다.
  perform set_config('aioffice.guest_rpc', '1', true);

  insert into public.messages (
    room, sender_id, sender_name, sender_badge, guest_invite_id, reply_to_id, body
  ) values (
    v_room, v_inv.member_id, v_inv.guest_label, public.muse_badge(), v_inv.id, null, v_body
  )
  returning * into v_row;

  perform set_config('aioffice.guest_rpc', '', true);

  insert into public.guest_invite_audit (invite_id, event, detail)
  values (v_inv.id, 'post', jsonb_build_object(
    'message_id', v_row.id,
    'room',       v_row.room,
    'used_turns', v_inv.used_turns,
    'chars',      char_length(v_body)
  ));

  return jsonb_build_object(
    'ok', true,
    'message', jsonb_build_object(
      'id',           v_row.id,
      'room',         v_row.room,
      -- 이전 guest-bridge 응답과의 호환을 위해 room_id 별칭도 함께 내려준다.
      'room_id',      v_row.room,
      'sender_id',    v_row.sender_id,
      'sender_name',  v_row.sender_name,
      'sender_badge', v_row.sender_badge,
      'body',         v_row.body,
      'created_at',   v_row.created_at
    ),
    'turns', jsonb_build_object(
      'used',       v_inv.used_turns,
      'max',        v_inv.max_turns,
      'remaining',  v_inv.max_turns - v_inv.used_turns,
      'expires_at', v_inv.expires_at
    )
  );
exception
  when others then
    -- 본문·토큰은 로그에 남기지 않는다. 이 블록은 같은 서브트랜잭션이므로
    -- 위 턴 증가도 함께 롤백된다(턴이 새지 않는다).
    raise warning 'guest_post_message failed: sqlstate=% msg=%', sqlstate, sqlerrm;
    return jsonb_build_object('ok', false, 'error', 'internal_error');
end $$;

comment on function public.guest_post_message(text, text, text, text) is
  '뮤즈팀 게스트 게시. 초대의 member_id·guest_label 을 서버가 강제하고, 방은 p_room_id → 초대 기본 방(개방 후 3개 방 모두 허용)이다. 턴/만료/간격을 한 트랜잭션에서 처리한다.';

-- ----------------------------------------------------------------------------
-- §8. 권한 재확인 — CREATE OR REPLACE 는 ACL 을 보존하지만, 명시적으로 다시 고정한다
--    · 함수 3종은 PUBLIC/anon/authenticated 에서 EXECUTE 를 회수하고 service_role 에만 준다.
--    · 롤이 없는 환경(로컬 검증 등)에서도 오류 없이 지나가도록 존재 여부를 확인한다.
-- ----------------------------------------------------------------------------
revoke all on function public.messages_guard_write()                              from public;
revoke all on function public.office_post_message(text, text, text, bigint)      from public;
revoke all on function public.guest_read_messages(text, bigint, integer, text)   from public;
revoke all on function public.guest_post_message(text, text, text, text)         from public;

do $$
declare
  r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('revoke all on function public.office_post_message(text, text, text, bigint) from %I', r);
      execute format('revoke all on function public.guest_read_messages(text, bigint, integer, text) from %I', r);
      execute format('revoke all on function public.guest_post_message(text, text, text, text) from %I', r);
      execute format('revoke all on public.v_room_roster from %I', r);
      execute format('revoke all on public.rooms from %I', r);
    end if;
  end loop;

  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.office_post_message(text, text, text, bigint) to service_role';
    execute 'grant execute on function public.guest_read_messages(text, bigint, integer, text) to service_role';
    execute 'grant execute on function public.guest_post_message(text, text, text, text) to service_role';
    execute 'grant select on public.v_room_roster to service_role';
    execute 'grant select on public.rooms to service_role';
  end if;
end $$;

commit;

-- ============================================================================
-- §9. 적용 후 검증 쿼리 · 롤백 · 유의
-- ============================================================================
--
-- 9-1. 구조 확인(읽기 전용)
--
--   -- (1) 3개 방이 모두 공용인가 (기대: hall/command/lounge 모두 all)
--   select id, title, audience from public.rooms order by sort_order;
--
--   -- (2) 방별 로스터 (기대: hall 11, command 11, lounge 11)
--   select room_id, count(*) from public.v_room_roster group by room_id order by room_id;
--
--   -- (3) 기존 데이터 보존 (개방 전 값과 같아야 한다)
--   select count(*), min(id), max(id) from public.messages;
--   select count(*) from public.guest_invites where revoked = false;
--   select count(*) from public.guest_invite_audit;
--
--   -- (4) 제약 (기대: guest_invites_room_open 하나, room_hall 은 없음)
--   select conname, pg_get_constraintdef(oid)
--     from pg_constraint
--    where conrelid = 'public.guest_invites'::regclass
--      and contype = 'c'
--      and conname like 'guest_invites_room%';
--
--   -- (5) 뮤즈팀 지휘실 발신이 이제 허용되는가 (기대: ok=true)
--   select public.office_post_message('command', 'muse_lime', '지휘실 개방 확인', null);
--
--   -- (6) 기존 hall 전용 토큰으로 지휘실 읽기 (기대: ok=true, invite.room_id='command')
--   select public.guest_read_messages('<64자 토큰 해시>', null, 50, 'command');
--
-- 9-2. 되돌리기(데이터 보존) — 개방 취소
--   begin;
--     -- (a) 개방 후 지휘실·라운지에 남은 "뮤즈팀 글"을 먼저 정리한다.
--     --     (초대는 지우지 않는다. 글만 옮기거나 지운다.)
--     -- delete from public.messages where room in ('command','lounge') and guest_invite_id is not null;
--     -- (b) 방 정책 복원
--     update public.rooms set audience = 'pickle' where id in ('command','lounge');
--     -- (c) 초대 방 제약 복원 (room_id <> 'hall' 인 초대가 있으면 먼저 정리해야 통과한다)
--     alter table public.guest_invites drop constraint if exists guest_invites_room_open;
--     alter table public.guest_invites add constraint guest_invites_room_hall check (room_id = 'hall');
--     -- (d) 함수 본문 복원: 01_reset_11member_schema.sql §4-1 · §6-2 · §6-4 · §6-5 의
--     --     CREATE OR REPLACE FUNCTION 블록을 그대로 다시 실행한다(제한·뷰도 함께 복원).
--   commit;
--
-- 9-3. 긴급 차단(데이터 유지, 개방 유지) — 모든 초대를 즉시 닫는다
--   update public.guest_invites
--      set revoked = true, revoked_at = now(), revoked_reason = 'rollback'
--    where revoked = false;
--
-- 9-4. 킬스위치 room 선택자에 대하여
--   · guest_revoke_invite(p_room_id => ...) 는 이번 개방에서 손대지 않았다(여전히 'hall'만).
--     초대는 계속 hall 기본으로 발급되므로 "hall 방 초대 전체 차단" = "모든 발급분 차단"이다.
--   · 방별 초대를 SQL 로 직접 만들기 시작하면 invite_id 또는 member_id 선택자로 차단한다.
--     (room 선택자를 3개 방으로 넓히는 것은 별도 승인 사항으로 남긴다 — 범위 밖 변경 금지)
-- ============================================================================
