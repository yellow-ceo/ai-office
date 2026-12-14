-- ============================================================================
-- AI 오피스 · 11명 통합 대회의실 — 피클팀 5명 + 뮤즈팀 4명 표시 이름(닉네임) 변경 (3/4)
--   03_rename_team_nicknames.sql
--   대상: Supabase 프로젝트 ekadpdvatkfrakdzxzpm (public 스키마)
--         · 01_reset_11member_schema.sql  → 이미 적용된 상태를 전제로 한다.
--         · 02_open_all_rooms_to_muse.sql → 이미 적용된 상태를 전제로 한다(§0 이 강제).
--   작성: 라임 차장 (2026-12-14) / 요청: 부장 피클 · 지시: 대표님 / 외부 독립 감사: 유자 과장
--
-- [목적]
--   대표님 지시(AI 오피스 hall #60·#61, command #62 및 지휘실 추가 지시)에 따라
--   **피클팀 5명과 뮤즈팀 4명의 표시 이름**을 한 번에 바꾼다. 두 팀 변경을 파일 하나로
--   묶은 이유: 같은 지시·같은 배포 창구에서 이뤄지는 이름 변경이고, 하나의 트랜잭션으로
--   처리하면 "피클팀만 바뀌고 뮤즈팀은 안 바뀐" 중간 상태가 생기지 않는다.
--   `member_id` 코드·팀(team)·직책(role)·이모지·정렬·권한·토큰·방 정책은 하나도 바꾸지 않는다.
--
--   [피클팀 5명]  (신규 추가 지시)
--   | member_id | display_name (현행 → 변경)      | guest_label |
--   | --------- | ------------------------------- | ----------- |
--   | norang    | 노랭이 부장  → **피클 노랭이 부장** | 해당 없음(아래 ②) |
--   | lime      | 라임 차장    → **피클 라임 차장**   | 해당 없음(아래 ②) |
--   | yuza      | 유자 과장    → **피클 유자 과장**   | 해당 없음(아래 ②) |
--   | gamgyul   | 감귤 대리    → **피클 감귤 대리**   | 해당 없음(아래 ②) |
--   | orange    | 오렌지 주임  → **피클 오렌지 주임** | 해당 없음(아래 ②) |
--
--   [뮤즈팀 4명]  (직전 지시 유지)
--   | member_id      | display_name (현행 → 변경) | guest_label (현행 → 변경) |
--   | -------------- | -------------------------- | ------------------------- |
--   | muse_norang    | 뮤즈 노랭이 부장 (무변경)  | (무변경)                  |
--   | muse_lime      | 뮤즈 차장  → **하늘 차장** | → **✨ 하늘 차장**        |
--   | muse_yuza      | 뮤즈 과장  → **바다 과장** | → **✨ 바다 과장**        |
--   | muse_gamgyul   | 뮤즈 대리  → **구름 대리** | → **✨ 구름 대리**        |
--   | muse_orange    | 뮤즈 주임  → **별이 주임** | → **✨ 별이 주임**        |
--
--   ①피클팀은 `display_name` 만 바꾼다. `role`(부장·차장·과장·대리·주임)은 직책이며
--     새 이름이 그 직책을 그대로 포함하므로(피클 라임 차장 = 피클 + 라임 + 차장) 불일치가 없다.
--   ②피클팀의 `guest_invites.guest_label` 은 **바꿀 레코드가 없다.** 01 의
--     `guest_invites_member_muse check (member_id in ('muse_norang', …))` 가 초대의
--     member_id 를 뮤즈팀 5명으로 제한하므로, 피클팀 멤버를 가리키는 초대 행은 스키마상
--     존재할 수 없다(§0-(6) 이 실측으로 확인하고, 0건이 아니면 중단한다).
--     없는 레코드를 새로 만들지 않는다 — 초대 발급은 guest_issue_invite()/guest-bridge 의
--     관리자 경로이고 이 마이그레이션의 일이 아니다. 따라서 이모지 접두사 규칙을
--     피클팀에 적용할 대상 자체가 없다(임의로 '✨' 를 붙이지 않는다).
--
-- [표시 이름이 실제로 쓰이는 지점 — 실측(01·02 스키마 기준)과 조치]
--   1) public.members.display_name                     → 이 스크립트가 UPDATE (정본)
--   2) public.v_members.label (= emoji||' '||display_name)   → 자동 반영(뷰 재정의 불필요)
--   3) public.v_room_roster.member_label (= emoji||' '||display_name)
--                                                      → 자동 반영(02 의 뷰 그대로)
--      · 이모지(members.emoji)는 환경마다 다를 수 있다(01 시드 기준 🐱·🍋·🍊·✨).
--        이 스크립트는 이모지를 바꾸지 않으며, §3-(6) 의 뷰 검증도 이모지를 상수로
--        비교하지 않고 DB 값(members.emoji)과 동적 결합해 비교한다.
--        → 이모지가 다른 DB 에서도 정상 결과를 위반으로 오판해 롤백되는 일이 없다.
--   4) guest_read_messages(): coalesce(m.sender_name, mem.display_name)
--      → 팀원 글(피클팀·뮤즈팀이 office_post_message 로 쓴 글)은 sender_name 이 NULL 이므로
--        **조회 시점의 members.display_name 이 즉시** 새 이름으로 보인다(과거 글 포함).
--        이는 스키마의 설계(팀원 행은 표기를 저장하지 않는다)이며 03 이 만든 변화가 아니다.
--   5) public.guest_invites.guest_label                → 뮤즈팀 4명만 UPDATE (초대 표기)
--        · guest_post_message() 가 새 글의 sender_name 을 이 값으로 고정한다.
--        · guest_read_messages() 응답의 invite.guest_label, v_active_invites.guest_label,
--          guest-bridge 의 GET /guest/read 가 이 값을 그대로 노출한다.
--   6) public.messages.sender_name (게스트 글이 저장한 표기 스냅샷)
--                                                      → **건드리지 않는다**(§"과거 글" 참조)
--   7) public.guest_invite_audit.detail (jsonb, 'issued' 이벤트의 guest_label 스냅샷)
--                                                      → **건드리지 않는다**(감사 로그 불변)
--   8) public.members.role ('부장'·'차장'·'과장'·'대리'·'주임') → **무변경**. 직책이지 닉네임이
--        아니며, guest_read_messages 가 팀원 글의 sender_badge 로 쓰는 값이다.
--   9) public.rooms.title / messages.body / 함수 본문 → 표시 이름을 담지 않는다(무관).
--   → 결론: 뷰·함수·트리거·제약은 **재정의가 필요 없다**. 이 스크립트에는 DDL 이 없다.
--
-- [과거 글의 발신자 표기 — 보존 판단]
--   · 게스트 글(guest_invite_id 있음): messages.sender_name 에 **글을 쓴 시점의 guest_label**
--     이 저장된다. 이는 그 시점의 기록이므로 **보존**한다(무손실 원칙). 따라서 개명 이전에
--     뮤즈팀이 초대 토큰으로 쓴 글은 화면에서 옛 표기(예: '✨ 뮤즈 차장')로 남는다.
--   · 팀원 글(guest_invite_id 없음): 표기를 저장하지 않으므로(01 설계) 조회 시 members 를
--     조인해 그린다 → 과거 글이 새 이름(예: '피클 라임 차장')으로 보인다. 저장된 값이 바뀌는
--     것이 아니라 "정본 이름을 참조하는 구조"의 결과다. 이 차이는 VALIDATION.md §4 에 정리했다.
--   · 과거 게스트 글까지 새 표기로 통일하려면 messages.sender_name 을 UPDATE 해야 하지만
--     그것은 **기록의 변경**이므로 임의로 하지 않고, 하단 §9-4 에 실행하지 않는 선택지로만
--     남겼다(대표님 판단 필요).
--
-- [비파괴 보장 — 이 스크립트가 하지 않는 일]
--   · DROP / TRUNCATE / DELETE / ALTER / CREATE 를 한 번도 쓰지 않는다(정적 검증으로 고정).
--     데이터 변경은 아래 2개 UPDATE 뿐이며, 둘 다 `is distinct from` 조건으로 0행이면
--     아무것도 쓰지 않는다.
--   · messages(전 컬럼·id·시퀀스) / guest_invite_audit / token_hash·token_prefix /
--     TTL·턴·만료·차단 상태 / rooms·권한·RLS·정책·트리거 / 초대 행의 수를 건드리지 않는다.
--   · 멱등: 두 번 실행해도 결과가 같다(2회차는 UPDATE 0행). §0 가드는 새 이름이 이미
--     들어간 상태도 정상 상태로 인정한다.
--   · 01 또는 02 가 적용되지 않은 DB 에서는 §0 에서 **명확한 문구로 중단**하고 전체
--     트랜잭션이 롤백된다(부분 적용 없음).
--
-- [적용 순서]
--   1) 01_reset_11member_schema.sql        (11명 스키마)        ← 이미 적용됨
--   2) 02_open_all_rooms_to_muse.sql       (3개 방 공용 개방)    ← 이미 적용됨
--   3) 이 파일(03)을 Supabase 대시보드 SQL Editor(postgres 롤)에서 1회 실행.
--      · 전체가 하나의 트랜잭션(begin ... commit)이다. 중간 오류 시 아무것도 반영되지 않는다.
--      · Edge Function(ai-office-proxy / guest-bridge) **재배포는 필요 없다** — 두 파일은
--        표시 이름을 하드코딩하지 않고 DB 값을 그대로 전달한다(검증: grep 결과 0건).
--      · 프론트(11명 UI)가 이름을 자체 보관한다면 그쪽 수정은 별도다(VALIDATION.md §8).
--   4) 배포 후 스모크: 로스터·각 방에서 9명 이름 확인 → 개명 대상 토큰으로 게스트 글
--      1건 작성(새 라벨 확인) → 옛 게스트 글 표기가 그대로인지 확인.
--
-- [롤백 방향]
--   · 이 스크립트는 데이터를 지우지 않으므로 되돌리기는 **역방향 UPDATE**로 충분하다.
--     하단 §9-2 에 새 이름 → 옛 이름으로 되돌리는 문장을 그대로 복사해 쓸 수 있게 두었다.
--   · 01·02 로 되돌릴 필요는 없다(03 은 01·02 산출물을 변경하지 않는다).
--   · 사고 시 데이터를 지키는 즉시 차단은 01·02 §9 의 초대 일괄 revoked 를 쓴다.
-- ============================================================================

begin;

-- 이 스크립트가 만드는 모든 객체는 public 스키마에 고정한다(01·02 와 동일).
set local search_path = public, pg_temp;

-- ----------------------------------------------------------------------------
-- §0. 사전 조건 가드 — 01·02 가 적용된 스키마 위에서만, 그리고 예상한 현재 값일 때만 진행
--    · 여기서 예외가 나면 트랜잭션 전체가 롤백되어 아무 데이터도 바뀌지 않는다.
--    · 새 이름이 이미 들어간 상태(멱등 재실행)는 정상 상태로 통과시킨다.
-- ----------------------------------------------------------------------------
do $$
declare
  v_n     integer;
  v_name  text;
  v_role  text;
  r       record;
begin
  -- (1) 01 적용 여부 — 테이블 5개·뷰 3개
  if to_regclass('public.members') is null
     or to_regclass('public.rooms') is null
     or to_regclass('public.messages') is null
     or to_regclass('public.guest_invites') is null
     or to_regclass('public.guest_invite_audit') is null then
    raise exception '선행 스키마가 없습니다. 01_reset_11member_schema.sql → 02_open_all_rooms_to_muse.sql → 이 파일(03) 순서로 적용하세요.';
  end if;

  if to_regclass('public.v_members') is null
     or to_regclass('public.v_room_roster') is null
     or to_regclass('public.v_active_invites') is null then
    raise exception '선행 뷰(v_members/v_room_roster/v_active_invites)가 없습니다. 01 적용 상태를 확인하세요.';
  end if;

  -- (2) 01 산출물 확인 — 구성원 11명, 피클팀 5명·뮤즈팀 5명
  select count(*) into v_n from public.members;
  if v_n <> 11 then
    raise exception 'members 가 11명이 아닙니다(현재 %명). 01_reset_11member_schema.sql 적용 상태를 확인하세요.', v_n;
  end if;

  select count(*) into v_n
    from public.members
   where id in ('norang', 'lime', 'yuza', 'gamgyul', 'orange');
  if v_n <> 5 then
    raise exception '피클팀 5명(norang ~ orange)이 모두 있지 않습니다(현재 %명). 01 적용 상태를 확인하세요.', v_n;
  end if;

  select count(*) into v_n
    from public.members
   where id in ('muse_norang', 'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange');
  if v_n <> 5 then
    raise exception '뮤즈팀 5명(muse_norang ~ muse_orange)이 모두 있지 않습니다(현재 %명). 01 적용 상태를 확인하세요.', v_n;
  end if;

  -- (3) 02 적용 여부 — 제약 이름(guest_invites_room_open) + 3개 방 audience='all'
  if not exists (
    select 1
      from pg_constraint
     where conrelid = 'public.guest_invites'::regclass
       and conname  = 'guest_invites_room_open'
  ) then
    raise exception '02_open_all_rooms_to_muse.sql 이 적용되지 않았습니다(guest_invites_room_open 제약 없음). 01 → 02 → 03 순서로 적용하세요.';
  end if;

  select count(*) into v_n
    from public.rooms
   where id in ('hall', 'command', 'lounge')
     and audience = 'all';
  if v_n <> 3 then
    raise exception '02_open_all_rooms_to_muse.sql 이 적용되지 않았습니다(audience=all 인 방이 %개, 기대 3). 01 → 02 → 03 순서로 적용하세요.', v_n;
  end if;

  -- (4) 대상 9명의 현재 값이 "옛 이름" 또는 "이미 새 이름"이어야 한다.
  --     직책(role)도 함께 확인한다 — role 이 다르면 다른 스키마/다른 사람을 건드릴 위험이 있다.
  --     그 밖의 값이면 예상 밖 상태이므로 중단한다(변경 없음).
  --     주의: 새 피클팀 이름은 옛 이름을 **문자열로 포함**한다('피클 라임 차장' ⊃ '라임 차장').
  --           아래 비교는 반드시 정확 일치(in / =)로 한다 — 부분 일치(LIKE)를 쓰지 않는다.
  for r in
    select *
      from (values
        -- 피클팀 5명 (지휘실 추가 지시)
        ('norang',       '노랭이 부장',   '피클 노랭이 부장', '부장'),
        ('lime',         '라임 차장',     '피클 라임 차장',   '차장'),
        ('yuza',         '유자 과장',     '피클 유자 과장',   '과장'),
        ('gamgyul',      '감귤 대리',     '피클 감귤 대리',   '대리'),
        ('orange',       '오렌지 주임',   '피클 오렌지 주임', '주임'),
        -- 뮤즈팀 4명 (직전 지시)
        ('muse_lime',    '뮤즈 차장',     '하늘 차장',        '차장'),
        ('muse_yuza',    '뮤즈 과장',     '바다 과장',        '과장'),
        ('muse_gamgyul', '뮤즈 대리',     '구름 대리',        '대리'),
        ('muse_orange',  '뮤즈 주임',     '별이 주임',        '주임')
      ) as t(id, old_name, new_name, role)
  loop
    select display_name, role into v_name, v_role
      from public.members
     where id = r.id;

    if not found then
      raise exception '멤버 % 가 없습니다. 01 적용 상태를 확인하세요.', r.id;
    end if;

    if v_role is distinct from r.role then
      raise exception '멤버 % 의 직책이 %(기대 %)입니다. 예상 밖 상태이므로 중단합니다(변경 없음).', r.id, v_role, r.role;
    end if;

    if v_name not in (r.old_name, r.new_name) then
      raise exception '멤버 % 의 표시명이 기대값(% 또는 %)이 아닌 % 입니다. 예상 밖 상태이므로 중단합니다(변경 없음).', r.id, r.old_name, r.new_name, v_name;
    end if;
  end loop;

  -- (5) 무변경 대상(대표님·뮤즈팀 부장)은 01 기준값이어야 한다. 다르면 중단한다.
  select display_name into v_name from public.members where id = 'ceo';
  if v_name is distinct from '대표님' then
    raise exception 'ceo 의 표시명이 01 기준값(대표님)과 다릅니다(현재 %). 예상 밖 상태이므로 중단합니다(변경 없음).', v_name;
  end if;

  select display_name into v_name from public.members where id = 'muse_norang';
  if v_name is distinct from '뮤즈 노랭이 부장' then
    raise exception 'muse_norang 의 표시명이 01 기준값(뮤즈 노랭이 부장)과 다릅니다(현재 %). 이 스크립트는 muse_norang 을 바꾸지 않으며, 예상 밖 상태이므로 중단합니다(변경 없음).', v_name;
  end if;

  -- (6) 피클팀 초대 레코드는 스키마상 존재할 수 없다(guest_invites_member_muse).
  --     0건이 아니면 이 스크립트의 가정이 깨진 것이므로 중단한다(라벨을 임의로 만들지 않는다).
  select count(*) into v_n
    from public.guest_invites
   where member_id in ('norang', 'lime', 'yuza', 'gamgyul', 'orange');
  if v_n <> 0 then
    raise exception '피클팀 초대 레코드가 %건 있습니다. guest_invites 는 뮤즈팀 5명 전용이어야 하므로 예상 밖 상태입니다. 중단합니다(변경 없음).', v_n;
  end if;
end $$;

-- ----------------------------------------------------------------------------
-- §1. members.display_name — 피클팀 5명 + 뮤즈팀 4명 = 9명만 새 이름으로 (정본 변경)
--    · member_id 코드는 그대로 둔다(WHERE 의 조인 키일 뿐, 값은 바뀌지 않는다).
--    · team·role·emoji·sort_order·created_at 은 SET 하지 않는다.
--    · `is distinct from` 조건 → 이미 새 이름이면 0행(멱등).
--    · 대표님(ceo)·뮤즈팀 부장(muse_norang)은 이 문장의 대상 목록에 없으므로 구조적으로
--      바뀔 수 없다.
-- ----------------------------------------------------------------------------
update public.members m
   set display_name = v.new_name
  from (values
    -- 피클팀 5명
    ('norang',       '피클 노랭이 부장'),
    ('lime',         '피클 라임 차장'),
    ('yuza',         '피클 유자 과장'),
    ('gamgyul',      '피클 감귤 대리'),
    ('orange',       '피클 오렌지 주임'),
    -- 뮤즈팀 4명
    ('muse_lime',    '하늘 차장'),
    ('muse_yuza',    '바다 과장'),
    ('muse_gamgyul', '구름 대리'),
    ('muse_orange',  '별이 주임')
  ) as v(id, new_name)
 where m.id = v.id
   and m.display_name is distinct from v.new_name;

-- ----------------------------------------------------------------------------
-- §2. guest_invites.guest_label — 뮤즈팀 4명이 보유한 **모든 초대**(활성·만료·차단 포함)의 표기
--    · 조건을 "옛 라벨 문자열"이 아니라 **member_id** 로 건다. 발급 시 관리자가 입력한
--      라벨 문자열은 환경마다 다를 수 있어 문자열 매칭은 놓칠 위험이 있다.
--    · 초대의 다른 컬럼(token_hash·token_prefix·room_id·member_id·ttl·턴·만료·차단·시각)은
--      SET 하지 않는다. 토큰은 해시 그대로이므로 **기존 링크가 계속 유효**하다.
--    · guest_invites 의 트리거는 BEFORE INSERT(스탬프)와 AFTER UPDATE OF revoked(감사)뿐이라
--      guest_label 만 바꾸는 이 UPDATE 는 감사 로그를 만들지 않는다(로그 불변).
--    · 피클팀은 대상이 아니다: member_id 제약(guest_invites_member_muse)상 피클팀 초대 행이
--      존재할 수 없고, §0-(6) 이 0건을 확인했다. 없는 레코드를 만들지 않는다.
--    · muse_norang 의 초대 라벨은 이 문장의 대상이 아니므로 그대로 남는다.
-- ----------------------------------------------------------------------------
update public.guest_invites g
   set guest_label = v.new_label
  from (values
    ('muse_lime',    '✨ 하늘 차장'),
    ('muse_yuza',    '✨ 바다 과장'),
    ('muse_gamgyul', '✨ 구름 대리'),
    ('muse_orange',  '✨ 별이 주임')
  ) as v(member_id, new_label)
 where g.member_id = v.member_id
   and g.guest_label is distinct from v.new_label;

-- ----------------------------------------------------------------------------
-- §3. 같은 트랜잭션 안에서 결과 검증 — 하나라도 어긋나면 예외로 전체 롤백
--    · 여기서 검사하는 것은 "이 스크립트가 바꾼 값"과 "바뀌면 안 되는 값"의 현재 상태다.
--      행 수준의 완전 보존(messages·감사 로그 전 컬럼)은 실행 검증(PGlite)에서 JSON
--      스냅샷 완전 일치로 증명한다(validation/db_test.ts). 여기서 행 수를 세어 비교하지 않는
--      이유: 운영 중 누군가 글을 쓰면 정상 INSERT 도 "불변 위반"처럼 보이기 때문이다.
--    · 옛 이름 잔존 검사는 **정확 일치**만 쓴다. 새 피클팀 이름이 옛 이름을 포함하므로
--      LIKE '%옛 이름%' 로 검사하면 정상 결과를 위반으로 오판한다.
--    · 환경 의존 값을 상수로 비교하지 않는다. 뷰 라벨의 이모지 부분은 members.emoji 를
--      읽어 결합해 비교하고(§3-(6)), '✨ ' 접두사가 붙은 guest_label 만 상수로 비교한다
--      (그 값은 §2 가 방금 쓴 값이므로 환경과 무관하다 — 요구사항이 '✨ ...' 를 명시).
-- ----------------------------------------------------------------------------
do $$
declare
  v_bad   integer;
  v_total integer;
  r       record;
begin
  -- (1) 대상 9명의 표시명이 정확히 새 이름인가
  for r in
    select *
      from (values
        ('norang',       '피클 노랭이 부장'),
        ('lime',         '피클 라임 차장'),
        ('yuza',         '피클 유자 과장'),
        ('gamgyul',      '피클 감귤 대리'),
        ('orange',       '피클 오렌지 주임'),
        ('muse_lime',    '하늘 차장'),
        ('muse_yuza',    '바다 과장'),
        ('muse_gamgyul', '구름 대리'),
        ('muse_orange',  '별이 주임')
      ) as t(id, new_name)
  loop
    if (select display_name from public.members where id = r.id) is distinct from r.new_name then
      raise exception '표시명 갱신 실패: % = % (기대 %)',
        r.id, (select display_name from public.members where id = r.id), r.new_name;
    end if;
  end loop;

  -- (2) 현행 표시명에 옛 이름이 하나도 없다 (정확 일치)
  select count(*) into v_bad
    from public.members
   where display_name in (
     '노랭이 부장', '라임 차장', '유자 과장', '감귤 대리', '오렌지 주임',    -- 피클팀 옛 값
     '뮤즈 차장', '뮤즈 과장', '뮤즈 대리', '뮤즈 주임'                     -- 뮤즈팀 옛 값
   );
  if v_bad <> 0 then
    raise exception '옛 표시명이 members 에 %건 남아 있습니다.', v_bad;
  end if;

  -- (3) 무변경 대상(대표님·뮤즈팀 부장)의 이름이 그대로인가
  select count(*) into v_bad
    from public.members
   where (id = 'ceo'         and display_name <> '대표님')
      or (id = 'muse_norang' and display_name <> '뮤즈 노랭이 부장');
  if v_bad <> 0 then
    raise exception '무변경 대상의 표시명이 달라졌습니다: %건', v_bad;
  end if;

  -- (4) 뮤즈팀 4명이 보유한 초대의 guest_label 이 전부 새 라벨인가
  select count(*) into v_bad
    from public.guest_invites g
    join (values
      ('muse_lime',    '✨ 하늘 차장'),
      ('muse_yuza',    '✨ 바다 과장'),
      ('muse_gamgyul', '✨ 구름 대리'),
      ('muse_orange',  '✨ 별이 주임')
    ) as v(member_id, new_label) on v.member_id = g.member_id
   where g.guest_label is distinct from v.new_label;
  if v_bad <> 0 then
    raise exception '초대 guest_label 갱신 실패: %건', v_bad;
  end if;

  -- (5) 피클팀 초대 레코드는 여전히 0건(새로 만들지 않았다)
  select count(*) into v_bad
    from public.guest_invites
   where member_id in ('norang', 'lime', 'yuza', 'gamgyul', 'orange');
  if v_bad <> 0 then
    raise exception '피클팀 초대 레코드가 생성되었습니다: %건 (만들지 않아야 함)', v_bad;
  end if;

  -- (6) 뷰가 정본을 그대로 반영하는가 — 이모지는 DB 값(members.emoji)과 **동적 결합**해 비교한다
  --     · 이모지·라벨을 상수로 비교하지 않는다. 운영 DB 의 members.emoji 가 01 시드
  --       (🐱·🍋·🍊·✨)와 다른 값(예: 🍏·🧃·🌟·💡·🧩·📝)이어도, 뷰가 정본을 그대로
  --       계산하면 통과하고, 뷰가 어긋나면(이모지 누락·다른 이모지) 환경과 무관하게 잡힌다.
  --       상수 비교로 두면 이모지가 다른 환경에서 정상 결과를 위반으로 오판해
  --       커밋 직전 전체 트랜잭션을 롤백시킨다(외부 감사 지적, 2026-12-14).
  --     · display_name 부분의 정확 일치는 (1) 이 이미 검증했다. 따라서 여기서
  --       label = emoji || ' ' || display_name 이면 label = <DB 이모지> + ' ' + <새 이름> 이다.
  --     · 아래 두 count 는 조인이 0행이 되어 "위반 0건"처럼 보이는 함정을 막는다
  --       (대상 9명이 실제로 조회됐는지 먼저 확인한다).
  select count(*) into v_total
    from public.v_members v
   where v.id in ('norang', 'lime', 'yuza', 'gamgyul', 'orange',
                  'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange');
  if v_total <> 9 then
    raise exception 'v_members 에서 개명 대상 9명을 찾지 못했습니다(%행). 01 적용 상태를 확인하세요.', v_total;
  end if;

  select count(*) into v_bad
    from public.v_members v
    join public.members m on m.id = v.id
   where v.id in ('norang', 'lime', 'yuza', 'gamgyul', 'orange',
                  'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange')
     and v.label is distinct from m.emoji || ' ' || m.display_name;
  if v_bad <> 0 then
    raise exception 'v_members 라벨이 정본(members.emoji || '' '' || display_name)과 어긋납니다: %건', v_bad;
  end if;

  select count(*) into v_total from public.v_room_roster;
  if v_total <> 33 then
    raise exception 'v_room_roster 가 33행이 아닙니다(%행). 02 적용 상태를 확인하세요.', v_total;
  end if;

  select count(*) into v_total
    from public.v_room_roster
   where member_id in ('norang', 'lime', 'yuza', 'gamgyul', 'orange',
                       'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange');
  if v_total <> 27 then
    raise exception 'v_room_roster 에서 개명 대상 9명(3방 × 9명 = 27행)을 찾지 못했습니다(%행).', v_total;
  end if;

  select count(*) into v_bad
    from public.v_room_roster vr
    join public.members m on m.id = vr.member_id
   where vr.member_id in ('norang', 'lime', 'yuza', 'gamgyul', 'orange',
                          'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange')
     and vr.member_label is distinct from m.emoji || ' ' || m.display_name;
  if v_bad <> 0 then
    raise exception 'v_room_roster 라벨이 정본(members.emoji || '' '' || display_name)과 어긋납니다: %건', v_bad;
  end if;

  -- (7) 활성 초대 뷰의 표기도 새 라벨인가 (초대가 하나도 없으면 검사 생략)
  if exists (select 1 from public.v_active_invites) then
    select count(*) into v_bad
      from public.v_active_invites a
      join (values
        ('muse_lime',    '✨ 하늘 차장'),
        ('muse_yuza',    '✨ 바다 과장'),
        ('muse_gamgyul', '✨ 구름 대리'),
        ('muse_orange',  '✨ 별이 주임')
      ) as v(member_id, new_label) on v.member_id = a.member_id
     where a.guest_label is distinct from v.new_label;
    if v_bad <> 0 then
      raise exception 'v_active_invites 라벨 갱신 실패: %건', v_bad;
    end if;
  end if;

  raise notice '03 팀 닉네임 변경 검증 통과: 피클팀 5명·뮤즈팀 4명 표시명, 뮤즈팀 초대 표기, 뷰 반영 확인';
end $$;

commit;

-- ============================================================================
-- §9. 적용 후 검증 쿼리 · 롤백 · 유의
-- ============================================================================
--
-- 9-1. 구조 확인(읽기 전용)
--
--   -- (1) 구성원 11명 표시명 (기대: 9명 새 이름, ceo·muse_norang 그대로)
--   select id, team, role, emoji, display_name, sort_order
--     from public.members order by sort_order;
--
--   -- (2) 옛 이름 잔존 0건 — 반드시 **정확 일치**로 검사한다(새 이름이 옛 이름을 포함한다)
--   select count(*) from public.members
--    where display_name in ('노랭이 부장','라임 차장','유자 과장','감귤 대리','오렌지 주임',
--                           '뮤즈 차장','뮤즈 과장','뮤즈 대리','뮤즈 주임');
--   -- (부분 일치 검사는 오판한다: '피클 라임 차장' 은 '라임 차장' 을 포함한다)
--
--   -- (3) 뷰 반영 (기대: 11행, label = emoji || ' ' || display_name)
--   select * from public.v_members;
--   select room_id, member_label from public.v_room_roster order by room_id, member_id;
--
--   -- (4) 초대 표기 (기대: 뮤즈팀 4명 소유 초대 전부 새 라벨, muse_norang 은 그대로,
--   --     피클팀 초대는 원래 0건)
--   select member_id, guest_label, room_id, revoked,
--          expires_at > now() as active
--     from public.guest_invites order by member_id, created_at desc;
--
--   -- (5) 과거 게스트 글 표기는 그대로인가 (보존 확인 — 옛 라벨이 남아 있는 것이 정상)
--   select id, room, sender_id, sender_name, created_at
--     from public.messages where guest_invite_id is not null order by id;
--
--   -- (6) 새 게스트 글의 표기 (기대: 새 라벨 '✨ 하늘 차장' 등, 배지 '[✨ 뮤즈팀]')
--   --     · 개명 대상 토큰으로 1건 게시한 뒤 확인한다.
--   select id, sender_id, sender_name, sender_badge
--     from public.messages where guest_invite_id is not null order by id desc limit 3;
--
--   -- (7) 토큰·권한 무변경 확인 (03 은 해시를 건드리지 않는다)
--   select member_id, token_prefix, ttl_minutes, max_turns, used_turns, revoked
--     from public.guest_invites order by member_id;
--   select relname, relrowsecurity from pg_class c join pg_namespace n on n.oid = c.relnamespace
--    where n.nspname = 'public'
--      and c.relname in ('members','rooms','messages','guest_invites','guest_invite_audit');
--
-- 9-2. 되돌리기(역방향 UPDATE — 데이터 보존, 01·02 는 그대로 둔다)
--   begin;
--     -- (a) 표시명: "옛 이름이 아닌 행(= 새 이름인 행)"만 되돌린다 → 2회 실행해도 안전.
--     --     정확 일치만 쓴다(새 이름이 옛 이름을 포함하므로 부분 일치 금지).
--     update public.members m
--        set display_name = v.old_name
--       from (values
--         ('norang',       '노랭이 부장'),
--         ('lime',         '라임 차장'),
--         ('yuza',         '유자 과장'),
--         ('gamgyul',      '감귤 대리'),
--         ('orange',       '오렌지 주임'),
--         ('muse_lime',    '뮤즈 차장'),
--         ('muse_yuza',    '뮤즈 과장'),
--         ('muse_gamgyul', '뮤즈 대리'),
--         ('muse_orange',  '뮤즈 주임')
--       ) as v(id, old_name)
--      where m.id = v.id
--        and m.display_name is distinct from v.old_name;
--
--     -- (b) 초대 표기: 같은 방식(새 라벨인 행만 옛 라벨로). 뮤즈팀 4명만 대상.
--     update public.guest_invites g
--        set guest_label = v.old_label
--       from (values
--         ('muse_lime',    '✨ 뮤즈 차장'),
--         ('muse_yuza',    '✨ 뮤즈 과장'),
--         ('muse_gamgyul', '✨ 뮤즈 대리'),
--         ('muse_orange',  '✨ 뮤즈 주임')
--       ) as v(member_id, old_label)
--      where g.member_id = v.member_id
--        and g.guest_label is distinct from v.old_label;
--   commit;
--   · 롤백은 03 이 바꾼 두 값만 되돌린다. messages·감사 로그·토큰은 03 이 건드리지 않았으므로
--     되돌릴 것이 없다. 롤백 후 새로 쓴 게스트 글은 그 시점의 새 라벨로 남는다(기록).
--
-- 9-3. 긴급 차단(데이터 유지) — 03 과 무관하게 초대를 모두 닫아야 할 때
--   update public.guest_invites
--      set revoked = true, revoked_at = now(), revoked_reason = 'rollback'
--    where revoked = false;
--
-- 9-4. 선택지(실행하지 않음) — 과거 게스트 글까지 새 표기로 통일하기
--   · 이 스크립트는 history 를 보존하므로 실행하지 않는다. 대표님이 "과거 글도 새 이름으로"
--     라고 지시하면 그때 별도 승인 후 아래를 쓴다(03 적용 후에만 유효):
--       update public.messages
--          set sender_name = '✨ 하늘 차장'
--        where guest_invite_id is not null
--          and sender_id = 'muse_lime'
--          and sender_name = '✨ 뮤즈 차장';
--     (트리거가 "guest 행의 sender_name = 초대 guest_label" 을 검사하므로, 초대 라벨이 먼저
--      새 값으로 바뀐 뒤(=03 적용 후)에만 통과한다.)
--   · 이 UPDATE 는 기록을 바꾸는 행위이고 되돌리려면 옛 라벨을 다시 알아야 하므로,
--     실행 전 messages 백업(SELECT ... 또는 pg_dump)이 필요하다.
--
-- 9-5. 유의
--   · 이 스크립트에는 DDL 이 없다(DROP/ALTER/CREATE 0건). 함수·뷰·제약·트리거·권한·RLS 는
--     실행 전후 완전히 동일하다(실행 검증에서 pg_get_functiondef·제약 정의·권한을 대조).
--   · Edge Function 재배포 불필요. 표시 이름은 DB 값으로 흐른다.
--   · 피클팀에는 초대 레코드가 없으므로(스키마 제약) guest_label 변경 대상이 없다.
--     피클팀에게도 초대를 발급하려면 별도 승인 + 제약 변경 과업이 필요하다(범위 밖).
--   · 11명 프론트가 이름을 하드코딩했다면 그 파일은 별도 수정 대상이다(이 스크립트 범위 밖).
--   · FK 는 `on update cascade` 이므로 member_id 가 바뀌면 초대·글이 따라 움직이지만,
--     이 스크립트는 **member_id 를 바꾸지 않는다**(표시명만 바꾼다).
-- ============================================================================
