-- ============================================================================
-- AI 오피스 · 11명 통합 대회의실 — DB 전체 초기화 스크립트 (1/3)
--   01_reset_11member_schema.sql
--   대상: Supabase 프로젝트 ekadpdvatkfrakdzxzpm (public 스키마) — 틀 유지
--   작성: 라임 차장 (2026-12-13) / 요청: 부장 피클 · 확정: 대표님
--
-- [경고 — 이 스크립트는 데이터를 전부 지운다]
--   기존 public.messages / public.guest_invites / public.guest_invite_audit 및
--   그에 딸린 뷰·함수·트리거·정책을 DROP ... CASCADE 로 제거한 뒤 새로 만든다.
--   운영 DB에 적용하기 전에 반드시 백업(Supabase > Database > Backups 또는
--   pg_dump)을 받고, 적용 시점을 대표님께 보고한다.
--   적용은 Supabase 대시보드 SQL Editor(= postgres 롤)에서 1회 실행한다.
--   전체가 하나의 트랜잭션(begin ... commit)이므로 중간에 오류가 나면 아무것도
--   반영되지 않는다(부분 적용 없음).
--
-- [이 스크립트가 만드는 것]
--   §1  공통 상수·유틸 함수            muse_badge() — 뮤즈팀 게스트 발신 배지
--   §2  members  (11명)                대표님 1 + 피클팀 5 + 뮤즈팀 5
--       rooms    (3개 방)              hall(11명) / command·lounge(피클팀 전용)
--   §3  guest_invites                 뮤즈팀 5명 초대(토큰 해시·만료·턴 상한·킬스위치)
--       guest_invites_audit           발급·차단·게시 감사 로그
--   §4  messages                      기존 컬럼 구조 그대로 + 11명/3방 무결성
--   §5  뷰                            v_members / v_room_roster / v_active_invites
--   §6  DB API (SECURITY DEFINER, service_role 전용)
--         office_list_messages / office_post_message / office_watch_messages
--         guest_read_messages / guest_post_message
--         guest_issue_invite / guest_list_invites / guest_revoke_invite
--   §7  RLS·권한                      anon/authenticated 전면 차단(정책 없음 = 거부)
--   §8  초기 공지 시딩                hall 첫 글 = 피클팀·뮤즈팀 통합 운영지침 7대 원칙
--   §9  검증 쿼리 · 되돌리기
--
-- [기존 프론트/프록시와의 호환 — private-bundle/index.html 기준]
--   · messages 응답 컬럼 이름을 그대로 유지한다:
--       id, room, sender_id, sender_name, sender_badge, guest_invite_id,
--       reply_to_id, body, created_at
--     (본문 컬럼명은 content/text 가 아니라 body 다. 기존 index.html·check.sh 와 동일)
--   · 프론트가 쓰는 엔드포인트/응답 형태도 유지한다.
--       ai-office-proxy : POST {action:"auth"|"list"|"send"} / GET(x-watch-secret)
--       guest-bridge    : GET /guest/read, POST /guest/post,
--                         POST /admin/invite, GET /admin/invite,
--                         POST /admin/invite/revoke
--   · collab_<id> 외부 협업방은 이번 재구축에서 폐지한다. 뮤즈팀은 초대 토큰으로
--     hall 에 직접 참여하고, command/lounge 는 외부 토큰으로 절대 들어올 수 없다.
--     (room CHECK 는 hall/command/lounge 3개만 허용)
--   · 팀원(대표님·피클팀·뮤즈팀) 글은 sender_name/sender_badge/guest_invite_id 가
--     모두 null 이다(프론트가 members 표기를 쓴다). 뮤즈팀 초대 토큰으로 들어온 글만
--     sender_name = guest_label, sender_badge = '[✨ 뮤즈팀]', guest_invite_id = 초대 id.
--
-- [핵심 설계 결정]
--   1) 권한의 단일 통로: anon/authenticated 는 어떤 테이블·함수에도 접근하지 못한다.
--      읽기·쓰기는 전부 SECURITY DEFINER 함수 8개로만 하고, 실행 권한은 service_role
--      에만 준다. Edge Function 이 service_role 키로 RPC 만 호출한다(테이블 직접 조작 없음).
--   2) 방 접근 규칙을 DB 에서 강제: messages BEFORE INSERT/UPDATE 트리거가
--      "뮤즈팀은 hall 에만 쓸 수 있다"를 검사한다. Edge Function 이 뚫려도 DB 가 막는다.
--   3) 게스트 표기 위조 불가: guest_invite_id 가 있는 행은 초대의 member_id·room_id·
--      guest_label 과 정확히 일치해야 하고, current_setting('aioffice.guest_rpc')='1'
--      (= guest_post_message() 안에서만 설정) 일 때만 들어올 수 있다.
--   4) 만료는 ttl_minutes 하나로 계산한다(BEFORE INSERT 트리거가 expires_at 을
--      created_at + ttl_minutes 로 스탬프). 상한 43,200분(30일)은 컬럼 CHECK +
--      트리거 클램프 + 함수 검증의 3중으로 막는다.
--   5) 턴 상한 1,000 도 같은 방식(컬럼 CHECK + 트리거 클램프 + 함수 검증).
--   6) 토큰 원문은 DB 에 저장하지 않는다. SHA-256 hex(64자)만 저장하고 조회는
--      해시 일치로만 한다(원문 복원 불가).
--   7) 본문 상한은 2,000자(Unicode 코드 포인트 = PostgreSQL char_length 기준)다.
--      Edge Function 도 같은 기준(Array.from 길이)으로 자른다.
-- ============================================================================

begin;

-- 이 스크립트가 만드는 모든 객체는 public 스키마에 고정한다.
set local search_path = public, pg_temp;

-- ----------------------------------------------------------------------------
-- §0. 기존 객체 정리 (DROP ... CASCADE)
--    · 이전 6명 체계의 messages / guest_invites / guest_invite_audit /
--      collab_ 방 / 게스트 RPC / 트리거 / 정책을 전부 제거한다.
--    · messages 를 참조하던 뷰·FK 는 CASCADE 로 함께 정리된다.
--    · 남아 있을 수 있는 이전 이름의 함수도 시그니처별로 지운다.
-- ----------------------------------------------------------------------------
drop view if exists public.v_active_invites cascade;
drop view if exists public.v_room_roster    cascade;
drop view if exists public.v_members        cascade;

drop table if exists public.messages            cascade;
drop table if exists public.guest_invite_audit  cascade;
drop table if exists public.guest_invites       cascade;
drop table if exists public.members             cascade;
drop table if exists public.rooms               cascade;

drop function if exists public.guest_post_message(text, text, text)        cascade;
drop function if exists public.guest_post_message(text, text, text, text)  cascade;
drop function if exists public.guest_read_messages(text, bigint, integer, text) cascade;
drop function if exists public.guest_issue_invite(text, text, text, integer, integer, integer, text) cascade;
drop function if exists public.guest_issue_invite(text, text, text, integer, integer, integer, text, text) cascade;
drop function if exists public.guest_list_invites(text, integer)           cascade;
drop function if exists public.guest_revoke_invite(uuid, text, text, text) cascade;
drop function if exists public.office_list_messages(bigint, integer)       cascade;
drop function if exists public.office_post_message(text, text, text, bigint) cascade;
drop function if exists public.office_watch_messages(bigint, integer)      cascade;
drop function if exists public.messages_guard_write()                      cascade;
drop function if exists public.messages_guard_guest_insert()               cascade;
drop function if exists public.guest_invites_audit_trg()                   cascade;
drop function if exists public.guest_invites_stamp()                       cascade;
drop function if exists public.muse_badge()                               cascade;

-- ----------------------------------------------------------------------------
-- §1. 공통 상수·유틸
-- ----------------------------------------------------------------------------
-- 뮤즈팀 초대 토큰으로 들어온 글의 서버 강제 배지.
-- guest-bridge.ts 의 GUEST_BADGE 상수와 반드시 같은 문자열이어야 한다(테스트로 고정).
create or replace function public.muse_badge()
returns text
language sql
immutable
as $$ select '[✨ 뮤즈팀]'::text $$;

comment on function public.muse_badge() is
  '뮤즈팀 게스트 발신 배지 상수. messages CHECK 및 guest_post_message() 가 이 값을 쓴다.';

-- ----------------------------------------------------------------------------
-- §2. members (11명) / rooms (3개 방)
-- ----------------------------------------------------------------------------
create table public.members (
  id           text        primary key,
  team         text        not null,
  role         text        not null,
  emoji        text        not null,
  display_name text        not null,
  sort_order   integer     not null unique,
  created_at   timestamptz not null default now(),

  constraint members_id_fmt check (
    id ~ '^(ceo|norang|lime|yuza|gamgyul|orange|muse_norang|muse_lime|muse_yuza|muse_gamgyul|muse_orange)$'
  ),
  constraint members_team_chk check (team in ('exec', 'pickle', 'muse')),
  constraint members_team_consistency check (
    (id = 'ceo' and team = 'exec')
    or (id ~ '^muse_' and team = 'muse')
    or (id in ('norang', 'lime', 'yuza', 'gamgyul', 'orange') and team = 'pickle')
  ),
  constraint members_role_len   check (char_length(role) between 1 and 20),
  constraint members_emoji_len  check (char_length(emoji) between 1 and 8),
  constraint members_name_len   check (char_length(display_name) between 1 and 40)
);

comment on table public.members is
  'AI 오피스 구성원 11명(대표님 1 + 피클팀 5 + 뮤즈팀 5). sender_id 의 유일한 원천이다.';
comment on column public.members.team is
  'exec=대표님, pickle=피클팀(내부), muse=뮤즈팀(초대 토큰으로 hall 참여).';
comment on column public.members.display_name is
  '표시 이름(이모지 제외). 프론트는 emoji || '' '' || display_name 으로 그린다.';

create table public.rooms (
  id         text    primary key,
  title      text    not null,
  emoji      text    not null,
  audience   text    not null,
  sort_order integer not null unique,

  constraint rooms_id_fmt check (id in ('hall', 'command', 'lounge')),
  constraint rooms_audience_chk check (audience in ('all', 'pickle')),
  constraint rooms_title_len check (char_length(title) between 1 and 40)
);

comment on table public.rooms is
  'AI 오피스 방 3개. audience=all 은 11명 전원, pickle 은 대표님+피클팀 5명 전용(외부 토큰 차단).';
comment on column public.rooms.audience is
  'all: 11명 전원(대표님·피클팀·뮤즈팀) / pickle: 대표님·피클팀 5명만. 뮤즈팀은 all 방에만 쓸 수 있다.';

insert into public.rooms (id, title, emoji, audience, sort_order) values
  ('hall',    '11인 대회의실', '🏛️', 'all',    1),
  ('command', '지휘실',        '💙', 'pickle', 2),
  ('lounge',  '라운지',        '🧶', 'pickle', 3);

insert into public.members (id, team, role, emoji, display_name, sort_order) values
  ('ceo',         'exec',   '대표님', '👑', '대표님',          1),
  ('norang',      'pickle', '부장',   '🐱', '노랭이 부장',      2),
  ('lime',        'pickle', '차장',   '🍋', '라임 차장',        3),
  ('yuza',        'pickle', '과장',   '🍊', '유자 과장',        4),
  ('gamgyul',     'pickle', '대리',   '🍊', '감귤 대리',        5),
  ('orange',      'pickle', '주임',   '🍊', '오렌지 주임',      6),
  ('muse_norang', 'muse',   '부장',   '✨', '뮤즈 노랭이 부장',  7),
  ('muse_lime',   'muse',   '차장',   '✨', '뮤즈 차장',        8),
  ('muse_yuza',   'muse',   '과장',   '✨', '뮤즈 과장',        9),
  ('muse_gamgyul','muse',   '대리',   '✨', '뮤즈 대리',       10),
  ('muse_orange', 'muse',   '주임',   '✨', '뮤즈 주임',       11);

-- ----------------------------------------------------------------------------
-- §3. guest_invites / guest_invite_audit — 뮤즈팀 5명 전용 초대
--    · 초대 1건 = 뮤즈팀 멤버 1명에게 hall 발언권 1개.
--    · room_id 는 'hall' 고정(기본값 + CHECK). command/lounge 는 초대 자체가 불가능.
--    · 토큰 원문은 저장하지 않는다. SHA-256 hex 만 저장.
-- ----------------------------------------------------------------------------
create table public.guest_invites (
  id                        uuid        primary key default gen_random_uuid(),

  token_hash                text        not null,
  token_prefix              text        not null,

  room_id                   text        not null default 'hall'
                                        references public.rooms(id) on update cascade on delete restrict,
  member_id                 text        not null
                                        references public.members(id) on update cascade on delete restrict,
  guest_label               text        not null,

  ttl_minutes               integer     not null default 10080,
  max_turns                 integer     not null default 100,
  used_turns                integer     not null default 0,
  min_post_interval_seconds integer     not null default 3,

  expires_at                timestamptz not null,

  revoked                   boolean     not null default false,
  revoked_at                timestamptz,
  revoked_reason            text,

  created_by                text        not null default 'admin',
  created_at                timestamptz not null default now(),
  last_post_at              timestamptz,
  last_read_at              timestamptz,

  constraint guest_invites_token_hash_key unique (token_hash),
  constraint guest_invites_token_hash_fmt check (token_hash ~ '^[0-9a-f]{64}$'),
  constraint guest_invites_token_prefix_fmt check (token_prefix ~ '^[0-9a-f]{8}$'),
  constraint guest_invites_room_hall check (room_id = 'hall'),
  constraint guest_invites_member_muse check (
    member_id in ('muse_norang', 'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange')
  ),
  constraint guest_invites_label_len  check (char_length(guest_label) between 1 and 40),
  constraint guest_invites_label_ctrl check (
    translate(guest_label, chr(10) || chr(13) || chr(9), '') !~ '[[:cntrl:]]'
  ),
  constraint guest_invites_label_trimmed check (guest_label = btrim(guest_label, E' \t\n\r')),
  constraint guest_invites_ttl_range  check (ttl_minutes between 1 and 43200),
  constraint guest_invites_turn_range check (max_turns between 1 and 1000 and used_turns >= 0),
  constraint guest_invites_turn_cap   check (used_turns <= max_turns),
  constraint guest_invites_interval_range check (min_post_interval_seconds between 0 and 3600),
  constraint guest_invites_expiry_order check (expires_at > created_at),
  constraint guest_invites_expiry_max   check (expires_at <= created_at + interval '30 days'),
  constraint guest_invites_revoked_pair check (
    (revoked = false and revoked_at is null)
    or (revoked = true and revoked_at is not null)
  ),
  constraint guest_invites_revoked_reason_len check (
    revoked_reason is null or char_length(revoked_reason) <= 200
  )
);

comment on table public.guest_invites is
  '뮤즈팀 5명 전용 초대. 토큰 원문은 저장하지 않고 SHA-256 hex 로만 식별한다. 초대는 삭제하지 않고 revoked 로 닫는다.';
comment on column public.guest_invites.token_hash is
  'SHA-256(token) hex 64자. 토큰 원문은 DB 에 저장하지 않으며 이 값으로만 조회한다.';
comment on column public.guest_invites.room_id is
  '항상 hall. command/lounge 는 CHECK 로 원천 차단한다.';
comment on column public.guest_invites.member_id is
  '이 초대가 대변하는 뮤즈팀 멤버. 게스트 글의 sender_id 는 이 값으로 서버가 고정한다.';
comment on column public.guest_invites.ttl_minutes is
  '초대 유효 시간(분). 최대 43,200분(30일). expires_at 은 BEFORE INSERT 트리거가 이 값으로 계산한다.';
comment on column public.guest_invites.max_turns is
  '게시 가능 턴 수. 최대 1,000. used_turns 는 guest_post_message() 에서만 증가한다.';
comment on column public.guest_invites.revoked is
  '킬스위치. true 가 되는 즉시 다음 read/post 부터 403.';

create index guest_invites_expires_idx
  on public.guest_invites (expires_at) where revoked = false;
create index guest_invites_member_idx
  on public.guest_invites (member_id, created_at desc);
create index guest_invites_created_idx
  on public.guest_invites (created_at desc);

-- expires_at 은 ttl_minutes 로만 계산한다(직접 입력 경로 제거 → 상한 우회 불가).
create or replace function public.guest_invites_stamp()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  -- 관리자 화면용 접두 8자. 어느 경로로 들어오든 해시와 항상 일치시킨다.
  new.token_prefix := left(new.token_hash, 8);
  new.ttl_minutes := least(greatest(coalesce(new.ttl_minutes, 10080), 1), 43200);
  new.max_turns   := least(greatest(coalesce(new.max_turns, 100), 1), 1000);
  new.guest_label := btrim(new.guest_label, E' \t\n\r');
  new.created_at  := coalesce(new.created_at, now());
  new.expires_at  := new.created_at + make_interval(mins => new.ttl_minutes);
  return new;
end $$;

drop trigger if exists guest_invites_stamp_ins on public.guest_invites;
create trigger guest_invites_stamp_ins
  before insert on public.guest_invites
  for each row execute function public.guest_invites_stamp();

create table public.guest_invite_audit (
  id         bigint      generated by default as identity primary key,
  invite_id  uuid        not null references public.guest_invites(id) on delete cascade,
  event      text        not null,
  detail     jsonb       not null default '{}'::jsonb,
  created_at timestamptz not null default now(),

  constraint guest_invite_audit_event_chk check (event in ('issued', 'revoked', 'post'))
);

comment on table public.guest_invite_audit is
  '초대 발급/차단/게시 감사 로그. 본문·토큰·개인정보는 저장하지 않고 id·턴 수·글자 수만 남긴다.';

create index guest_invite_audit_invite_idx
  on public.guest_invite_audit (invite_id, created_at desc);

create or replace function public.guest_invites_audit_trg()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    insert into public.guest_invite_audit (invite_id, event, detail)
    values (new.id, 'issued', jsonb_build_object(
      'room_id',     new.room_id,
      'member_id',   new.member_id,
      'guest_label', new.guest_label,
      'ttl_minutes', new.ttl_minutes,
      'max_turns',   new.max_turns,
      'expires_at',  new.expires_at,
      'created_by',  new.created_by
    ));
    return new;
  end if;

  if tg_op = 'UPDATE' and new.revoked and not old.revoked then
    insert into public.guest_invite_audit (invite_id, event, detail)
    values (new.id, 'revoked', jsonb_build_object(
      'member_id',  new.member_id,
      'used_turns', new.used_turns,
      'max_turns',  new.max_turns,
      'reason',     new.revoked_reason
    ));
    return new;
  end if;

  return new;
end $$;

drop trigger if exists guest_invites_audit_ins on public.guest_invites;
create trigger guest_invites_audit_ins
  after insert on public.guest_invites
  for each row execute function public.guest_invites_audit_trg();

drop trigger if exists guest_invites_audit_upd on public.guest_invites;
create trigger guest_invites_audit_upd
  after update of revoked on public.guest_invites
  for each row execute function public.guest_invites_audit_trg();

-- ----------------------------------------------------------------------------
-- §4. messages — 기존 컬럼 구조 유지 + 11명/3방/게스트 무결성
--    id / room / sender_id / reply_to_id / body / created_at  ← 기존 그대로
--    sender_name / sender_badge / guest_invite_id             ← 게스트 표기용(nullable)
-- ----------------------------------------------------------------------------
create table public.messages (
  id              bigint      generated by default as identity primary key,
  room            text        not null
                              references public.rooms(id) on update cascade on delete restrict,
  sender_id       text        not null
                              references public.members(id) on update cascade on delete restrict,
  sender_name     text,
  sender_badge    text,
  guest_invite_id uuid        references public.guest_invites(id) on update cascade on delete restrict,
  reply_to_id     bigint      references public.messages(id) on delete set null,
  body            text        not null,
  created_at      timestamptz not null default now(),

  -- 2,000자 = Unicode 코드 포인트 기준(JS Array.from 길이와 동일한 척도).
  constraint messages_body_len      check (char_length(body) between 1 and 2000),
  constraint messages_body_trimmed  check (body = btrim(body, E' \t\n\r')),
  constraint messages_body_no_ctrl  check (
    translate(body, chr(10) || chr(13) || chr(9), '') !~ '[[:cntrl:]]'
  ),
  constraint messages_sender_name_len check (
    sender_name is null or char_length(sender_name) between 1 and 40
  ),
  -- 게스트 행과 팀원 행의 표기 형태를 DB 에서 고정한다(위조 불가).
  constraint messages_display_fields check (
    (guest_invite_id is null and sender_name is null and sender_badge is null)
    or (
      guest_invite_id is not null
      and sender_name is not null
      and sender_badge = public.muse_badge()
    )
  )
);

comment on table public.messages is
  'AI 오피스 대화. 방·발신자·게스트 표기의 무결성은 이 테이블의 제약과 트리거가 강제한다.';
comment on column public.messages.body is
  '본문. 기존 프론트/프록시와 호환되는 컬럼명(body). 최대 2,000자(코드 포인트).';
comment on column public.messages.sender_name is
  '뮤즈팀 초대 토큰으로 들어온 글의 guest_label. 팀원 글은 null(프론트가 members 표기).';
comment on column public.messages.sender_badge is
  '게스트 행은 [✨ 뮤즈팀] 고정. 팀원 행은 null.';
comment on column public.messages.guest_invite_id is
  '게스트 발신 행의 초대 id. 초대는 삭제하지 않으므로 on delete restrict.';

create index messages_room_id_idx   on public.messages (room, id);
create index messages_created_at_idx on public.messages (created_at);
create index messages_sender_idx    on public.messages (sender_id, id desc);
create index messages_guest_idx     on public.messages (guest_invite_id)
  where guest_invite_id is not null;

-- ----------------------------------------------------------------------------
-- §4-1. 쓰기 가드 — 방 접근·본문·답글·게스트 표기 무결성을 한 곳에서 강제
--    · 뮤즈팀(muse)은 hall 에만 쓸 수 있다(command/lounge 는 42501).
--    · 게스트 행은 guest_post_message() 안에서만(current_setting='1') 들어올 수 있고,
--      초대의 member_id·room_id·guest_label 과 정확히 일치해야 한다.
--    · 팀원 행은 sender_name/sender_badge 를 가질 수 없다(배지 위조 차단).
--    · reply_to_id 는 같은 방의 글만 가리킬 수 있다.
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
  -- 1) 발신자·방 접근 권한
  select m.team, r.audience
    into v_team, v_audience
    from public.members m
    join public.rooms r on r.id = new.room
   where m.id = new.sender_id;

  if not found then
    raise exception 'unknown sender_id or room: % / %', new.sender_id, new.room
      using errcode = '23503';
  end if;

  if v_audience = 'pickle' and v_team = 'muse' then
    raise exception 'muse members may only write in hall'
      using errcode = '42501';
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
    if v_inv.member_id <> new.sender_id or v_inv.room_id <> new.room then
      raise exception 'guest row does not match its invite' using errcode = '42501';
    end if;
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

drop trigger if exists messages_guard_write on public.messages;
create trigger messages_guard_write
  before insert or update on public.messages
  for each row execute function public.messages_guard_write();

-- ----------------------------------------------------------------------------
-- §5. 뷰 — 구성원·방 인원·활성 초대(운영/검증/프론트 편의)
-- ----------------------------------------------------------------------------
create view public.v_members as
  select id,
         team,
         role,
         emoji,
         display_name,
         emoji || ' ' || display_name as label,
         sort_order
    from public.members
   order by sort_order;

comment on view public.v_members is
  '11명 구성원 + 표시 라벨(emoji + display_name). sort_order 순.';

create view public.v_room_roster as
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
  '방별 참여 가능 인원. hall=11명, command/lounge=6명(대표님+피클팀).';

create view public.v_active_invites as
  select id,
         token_prefix,
         room_id,
         member_id,
         guest_label,
         ttl_minutes,
         max_turns,
         used_turns,
         max_turns - used_turns as remaining_turns,
         expires_at,
         created_by,
         created_at,
         last_post_at,
         last_read_at
    from public.guest_invites
   where revoked = false
     and expires_at > now()
   order by created_at desc;

comment on view public.v_active_invites is
  '활성 초대 목록(토큰 해시 제외). 관리자 화면/검증용.';

-- ----------------------------------------------------------------------------
-- §6. DB API — SECURITY DEFINER, service_role 전용
--    모든 함수는 예외 대신 {ok:false, error:'code'} 를 돌려준다(내부 메시지 노출 금지).
--    HTTP 상태 매핑은 Edge Function(ai-office-proxy.ts / guest-bridge.ts)이 담당한다.
-- ----------------------------------------------------------------------------

-- 6-1. office_list_messages ------------------------------------------------
--   프론트 list 액션. after_id=0/생략 → 최신 limit 건을 오름차순으로,
--   after_id>0 → id > after_id 를 오름차순으로 limit 건.
create or replace function public.office_list_messages(
  p_after_id bigint default 0,
  p_limit    integer default 200
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  c_limit_max constant integer := 200;
  v_limit     integer := least(greatest(coalesce(p_limit, 200), 1), c_limit_max);
  v_msgs      jsonb;
begin
  if coalesce(p_after_id, 0) > 0 then
    with picked as (
      select * from public.messages
       where id > p_after_id
       order by id asc
       limit v_limit
    )
    select coalesce(jsonb_agg(to_jsonb(picked) order by picked.id), '[]'::jsonb)
      into v_msgs
      from picked;
  else
    with picked as (
      select * from public.messages
       order by id desc
       limit v_limit
    )
    select coalesce(jsonb_agg(to_jsonb(picked) order by picked.id), '[]'::jsonb)
      into v_msgs
      from picked;
  end if;

  return jsonb_build_object(
    'ok', true,
    'count', jsonb_array_length(v_msgs),
    'messages', v_msgs
  );
end $$;

comment on function public.office_list_messages(bigint, integer) is
  'AI 오피스 list 액션. 초기 로드는 최신 200건을 오름차순으로, 증분은 id > after_id.';

-- 6-2. office_post_message -------------------------------------------------
--   프론트 send 액션. 11명 sender_id 모두 허용하되 뮤즈팀은 hall 전용.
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
  if p_room <> 'hall' and exists (
    select 1 from public.members where id = p_sender_id and team = 'muse'
  ) then
    return jsonb_build_object('ok', false, 'error', 'room_forbidden');
  end if;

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
  'AI 오피스 send 액션. 11명 발신·3개 방·답글을 처리하고 방 접근/표기 무결성은 트리거가 강제한다.';

-- 6-3. office_watch_messages ----------------------------------------------
--   check.sh 전용. 대표님(ceo) 발언만, 기존 3개 방에서 id > last_id.
create or replace function public.office_watch_messages(
  p_last_id bigint default 0,
  p_limit   integer default 50
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  c_limit_max constant integer := 50;
  v_limit     integer := least(greatest(coalesce(p_limit, 50), 1), c_limit_max);
  v_msgs      jsonb;
begin
  with picked as (
    select * from public.messages
     where sender_id = 'ceo'
       and room in ('hall', 'command', 'lounge')
       and id > coalesce(p_last_id, 0)
     order by id asc
     limit v_limit
  )
  select coalesce(jsonb_agg(to_jsonb(picked) order by picked.id), '[]'::jsonb)
    into v_msgs
    from picked;

  return jsonb_build_object('ok', true, 'messages', v_msgs);
end $$;

comment on function public.office_watch_messages(bigint, integer) is
  'check.sh 감시용. 대표님(ceo) 발언만 id 오름차순 최대 50건.';

-- 6-4. guest_read_messages -------------------------------------------------
--   토큰에 매핑된 방(항상 hall)의 글만 반환. 턴을 소모하지 않는다.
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
  if p_room_id is not null and p_room_id <> v_inv.room_id then
    return jsonb_build_object('ok', false, 'error', 'room_forbidden');
  end if;

  v_limit := least(greatest(coalesce(p_limit, 50), 1), c_page_max);

  with picked as (
    select m.id,
           m.sender_id,
           coalesce(m.sender_name, mem.display_name) as sender_name,
           coalesce(m.sender_badge, mem.role)        as sender_badge,
           m.body,
           m.created_at,
           m.reply_to_id
      from public.messages m
      join public.members mem on mem.id = m.sender_id
     where m.room = v_inv.room_id
       and (p_after_id is null or m.id > p_after_id)
     order by m.id asc
     limit v_limit
  )
  select coalesce(
           jsonb_agg(
             jsonb_build_object(
               'id',           p.id,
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
      'room_id',         v_inv.room_id,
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
  '뮤즈팀 게스트 읽기 전용. 초대의 방(hall) 글만 반환하고 room_id 가 다르면 room_forbidden.';

-- 6-5. guest_post_message --------------------------------------------------
--   초대 검증 → 게시 간격 → 조건부 턴 증가 → 메시지 삽입(서버 표기 강제) → 감사 로그.
--   요청의 sender_id 는 신뢰하지 않는다. 초대의 member_id 로만 게시한다.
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

  -- 2) 방·발신자 강제: 요청이 다른 방/다른 멤버를 주장하면 거부한다.
  if p_room_id is not null and p_room_id <> v_inv.room_id then
    return jsonb_build_object('ok', false, 'error', 'room_forbidden');
  end if;
  if p_sender_id is not null and p_sender_id <> v_inv.member_id then
    return jsonb_build_object('ok', false, 'error', 'sender_mismatch');
  end if;

  -- 3) 본문 검증(코드 포인트 2,000자)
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

  -- 4) 게시 간격(인스턴스와 무관하게 DB 가 강제)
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

  -- 5) 조건부 1회 증가(잠금 후에도 조건 재확인)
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

  -- 6) 메시지 삽입 — 발신 표기는 초대값으로 서버가 고정한다.
  perform set_config('aioffice.guest_rpc', '1', true);

  insert into public.messages (
    room, sender_id, sender_name, sender_badge, guest_invite_id, reply_to_id, body
  ) values (
    v_inv.room_id, v_inv.member_id, v_inv.guest_label, public.muse_badge(), v_inv.id, null, v_body
  )
  returning * into v_row;

  perform set_config('aioffice.guest_rpc', '', true);

  insert into public.guest_invite_audit (invite_id, event, detail)
  values (v_inv.id, 'post', jsonb_build_object(
    'message_id', v_row.id,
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
  '뮤즈팀 게스트 게시 전용. 초대의 member_id·guest_label·hall 을 서버가 강제하고 턴/만료/간격을 한 트랜잭션에서 처리한다.';

-- 6-6. guest_issue_invite --------------------------------------------------
--   관리자(Edge Function) 전용. 토큰 해시만 받고 원문은 만들지 않는다(원문은 브리지가 생성).
create or replace function public.guest_issue_invite(
  p_token_hash              text,
  p_member_id               text,
  p_guest_label             text,
  p_ttl_minutes             integer default 10080,
  p_max_turns               integer default 100,
  p_min_post_interval_seconds integer default 3,
  p_created_by              text default 'admin'
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_ttl    integer := least(greatest(coalesce(p_ttl_minutes, 10080), 1), 43200);
  v_turns  integer := least(greatest(coalesce(p_max_turns, 100), 1), 1000);
  v_inter  integer := least(greatest(coalesce(p_min_post_interval_seconds, 3), 0), 3600);
  v_label  text    := btrim(coalesce(p_guest_label, ''), E' \t\n\r');
  v_by     text    := btrim(coalesce(p_created_by, 'admin'), E' \t\n\r');
  v_row    public.guest_invites%rowtype;
begin
  if p_token_hash is null or p_token_hash !~ '^[0-9a-f]{64}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid_token_hash');
  end if;
  if p_member_id is null
     or p_member_id not in ('muse_norang', 'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange') then
    return jsonb_build_object('ok', false, 'error', 'invalid_member_id');
  end if;
  if v_label = '' or char_length(v_label) > 40
     or translate(v_label, chr(10) || chr(13) || chr(9), '') ~ '[[:cntrl:]]' then
    return jsonb_build_object('ok', false, 'error', 'invalid_guest_label');
  end if;
  if v_by = '' or char_length(v_by) > 40 then
    v_by := 'admin';
  end if;

  insert into public.guest_invites (
    token_hash, token_prefix, room_id, member_id, guest_label,
    ttl_minutes, max_turns, min_post_interval_seconds, created_by
  ) values (
    p_token_hash, left(p_token_hash, 8), 'hall', p_member_id, v_label,
    v_ttl, v_turns, v_inter, v_by
  )
  returning * into v_row;

  return jsonb_build_object(
    'ok', true,
    'invite', jsonb_build_object(
      'id',             v_row.id,
      'token_prefix',   v_row.token_prefix,
      'room_id',        v_row.room_id,
      'member_id',      v_row.member_id,
      'guest_label',    v_row.guest_label,
      'ttl_minutes',    v_row.ttl_minutes,
      'max_turns',      v_row.max_turns,
      'used_turns',     v_row.used_turns,
      'remaining_turns',v_row.max_turns - v_row.used_turns,
      'min_post_interval_seconds', v_row.min_post_interval_seconds,
      'expires_at',     v_row.expires_at,
      'revoked',        v_row.revoked,
      'created_by',     v_row.created_by,
      'created_at',     v_row.created_at
    )
  );
exception
  when unique_violation then
    return jsonb_build_object('ok', false, 'error', 'token_collision');
  when others then
    raise warning 'guest_issue_invite failed: sqlstate=% msg=%', sqlstate, sqlerrm;
    return jsonb_build_object('ok', false, 'error', 'internal_error');
end $$;

comment on function public.guest_issue_invite(text, text, text, integer, integer, integer, text) is
  '초대 발급. 뮤즈팀 5명만, TTL 최대 43,200분·턴 최대 1,000 으로 클램프해 저장한다.';

-- 6-7. guest_list_invites --------------------------------------------------
create or replace function public.guest_list_invites(
  p_status text default 'all',
  p_limit  integer default 50
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_status text := lower(coalesce(p_status, 'all'));
  v_limit  integer := least(greatest(coalesce(p_limit, 50), 1), 200);
  v_list   jsonb;
begin
  if v_status not in ('all', 'active', 'revoked', 'expired') then
    return jsonb_build_object('ok', false, 'error', 'invalid_status');
  end if;

  with picked as (
    select *
      from public.guest_invites i
     where (v_status = 'all')
        or (v_status = 'active'  and not i.revoked and i.expires_at > now())
        or (v_status = 'revoked' and i.revoked)
        or (v_status = 'expired' and not i.revoked and i.expires_at <= now())
     order by i.created_at desc
     limit v_limit
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id',              p.id,
           'token_prefix',    p.token_prefix,
           'room_id',         p.room_id,
           'member_id',       p.member_id,
           'guest_label',     p.guest_label,
           'ttl_minutes',     p.ttl_minutes,
           'max_turns',       p.max_turns,
           'used_turns',      p.used_turns,
           'remaining_turns', p.max_turns - p.used_turns,
           'expires_at',      p.expires_at,
           'revoked',         p.revoked,
           'revoked_at',      p.revoked_at,
           'revoked_reason',  p.revoked_reason,
           'created_by',      p.created_by,
           'created_at',      p.created_at,
           'last_post_at',    p.last_post_at,
           'last_read_at',    p.last_read_at
         ) order by p.created_at desc), '[]'::jsonb)
    into v_list
    from picked p;

  return jsonb_build_object(
    'ok', true,
    'status', v_status,
    'count', jsonb_array_length(v_list),
    'invites', v_list
  );
end $$;

comment on function public.guest_list_invites(text, integer) is
  '초대 목록(토큰 해시 제외). status=all|active|revoked|expired.';

-- 6-8. guest_revoke_invite -------------------------------------------------
--   킬스위치. invite_id / member_id / room_id 중 하나로 지정한다.
--   room_id=hall 은 활성 초대가 1건일 때만 허용한다(전체 차단 사고 방지).
create or replace function public.guest_revoke_invite(
  p_invite_id uuid  default null,
  p_member_id text  default null,
  p_room_id   text  default null,
  p_reason    text  default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_reason  text := btrim(coalesce(p_reason, ''), E' \t\n\r');
  v_count   integer := 0;
  v_active  integer := 0;
begin
  if v_reason = '' then
    v_reason := 'revoked_by_admin';
  end if;
  if char_length(v_reason) > 200 then
    v_reason := left(v_reason, 200);
  end if;

  if (p_invite_id is not null)::int
     + (nullif(btrim(coalesce(p_member_id, ''), E' \t\n\r'), '') is not null)::int
     + (nullif(btrim(coalesce(p_room_id, ''), E' \t\n\r'), '') is not null)::int <> 1 then
    return jsonb_build_object('ok', false, 'error', 'invalid_selector');
  end if;

  if p_invite_id is not null then
    update public.guest_invites
       set revoked = true, revoked_at = now(), revoked_reason = v_reason
     where id = p_invite_id and revoked = false;
    get diagnostics v_count = row_count;

    if v_count = 0 then
      if exists (select 1 from public.guest_invites where id = p_invite_id) then
        return jsonb_build_object('ok', true, 'revoked_count', 0, 'already_revoked', true);
      end if;
      return jsonb_build_object('ok', false, 'error', 'not_found');
    end if;
    return jsonb_build_object('ok', true, 'revoked_count', v_count, 'already_revoked', false);
  end if;

  if nullif(btrim(coalesce(p_member_id, ''), E' \t\n\r'), '') is not null then
    if p_member_id not in ('muse_norang', 'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange') then
      return jsonb_build_object('ok', false, 'error', 'invalid_member_id');
    end if;
    update public.guest_invites
       set revoked = true, revoked_at = now(), revoked_reason = v_reason
     where member_id = p_member_id and revoked = false;
    get diagnostics v_count = row_count;
    return jsonb_build_object('ok', true, 'revoked_count', v_count, 'already_revoked', false);
  end if;

  -- room_id 지정: 활성 초대가 정확히 1건일 때만
  if p_room_id <> 'hall' then
    return jsonb_build_object('ok', false, 'error', 'invalid_room');
  end if;
  select count(*) into v_active
    from public.guest_invites
   where room_id = p_room_id and revoked = false;
  if v_active = 0 then
    return jsonb_build_object('ok', true, 'revoked_count', 0, 'already_revoked', true);
  end if;
  if v_active > 1 then
    return jsonb_build_object('ok', false, 'error', 'ambiguous_selector', 'active_count', v_active);
  end if;

  update public.guest_invites
     set revoked = true, revoked_at = now(), revoked_reason = v_reason
   where room_id = p_room_id and revoked = false;
  get diagnostics v_count = row_count;
  return jsonb_build_object('ok', true, 'revoked_count', v_count, 'already_revoked', false);
exception
  when others then
    raise warning 'guest_revoke_invite failed: sqlstate=% msg=%', sqlstate, sqlerrm;
    return jsonb_build_object('ok', false, 'error', 'internal_error');
end $$;

comment on function public.guest_revoke_invite(uuid, text, text, text) is
  '초대 킬스위치. invite_id 또는 member_id 로 즉시 차단하고 감사 로그를 남긴다.';

-- ----------------------------------------------------------------------------
-- §7. RLS·권한 — anon/authenticated 전면 차단, service_role 은 RPC 만
--    · RLS 활성 + 정책 없음 = anon/authenticated 는 SELECT 조차 불가.
--    · 테이블 쓰기는 SECURITY DEFINER 함수(소유자 권한)로만 일어난다.
--    · service_role 에는 조회(select)와 함수 실행만 준다(직접 쓰기 권한 없음).
-- ----------------------------------------------------------------------------
alter table public.members            enable row level security;
alter table public.rooms              enable row level security;
alter table public.messages           enable row level security;
alter table public.guest_invites      enable row level security;
alter table public.guest_invite_audit enable row level security;

-- 기본적으로 PostgreSQL 함수는 PUBLIC 에 EXECUTE 가 열려 있다. 반드시 회수한다.
revoke all on function public.muse_badge()                                                 from public;
revoke all on function public.office_list_messages(bigint, integer)                        from public;
revoke all on function public.office_post_message(text, text, text, bigint)                from public;
revoke all on function public.office_watch_messages(bigint, integer)                       from public;
revoke all on function public.guest_read_messages(text, bigint, integer, text)             from public;
revoke all on function public.guest_post_message(text, text, text, text)                   from public;
revoke all on function public.guest_issue_invite(text, text, text, integer, integer, integer, text) from public;
revoke all on function public.guest_list_invites(text, integer)                            from public;
revoke all on function public.guest_revoke_invite(uuid, text, text, text)                  from public;

do $$
declare
  r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('revoke all on public.members, public.rooms, public.messages, public.guest_invites, public.guest_invite_audit from %I', r);
      execute format('revoke all on public.v_members, public.v_room_roster, public.v_active_invites from %I', r);
      execute format('revoke all on function public.muse_badge() from %I', r);
      execute format('revoke all on function public.office_list_messages(bigint, integer) from %I', r);
      execute format('revoke all on function public.office_post_message(text, text, text, bigint) from %I', r);
      execute format('revoke all on function public.office_watch_messages(bigint, integer) from %I', r);
      execute format('revoke all on function public.guest_read_messages(text, bigint, integer, text) from %I', r);
      execute format('revoke all on function public.guest_post_message(text, text, text, text) from %I', r);
      execute format('revoke all on function public.guest_issue_invite(text, text, text, integer, integer, integer, text) from %I', r);
      execute format('revoke all on function public.guest_list_invites(text, integer) from %I', r);
      execute format('revoke all on function public.guest_revoke_invite(uuid, text, text, text) from %I', r);
      execute format('revoke all on sequence public.messages_id_seq from %I', r);
      execute format('revoke all on sequence public.guest_invite_audit_id_seq from %I', r);
    end if;
  end loop;

  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant usage on schema public to service_role';
    execute 'grant select on public.members, public.rooms, public.messages, public.guest_invites, public.guest_invite_audit to service_role';
    execute 'grant select on public.v_members, public.v_room_roster, public.v_active_invites to service_role';
    execute 'grant execute on function public.muse_badge() to service_role';
    execute 'grant execute on function public.office_list_messages(bigint, integer) to service_role';
    execute 'grant execute on function public.office_post_message(text, text, text, bigint) to service_role';
    execute 'grant execute on function public.office_watch_messages(bigint, integer) to service_role';
    execute 'grant execute on function public.guest_read_messages(text, bigint, integer, text) to service_role';
    execute 'grant execute on function public.guest_post_message(text, text, text, text) to service_role';
    execute 'grant execute on function public.guest_issue_invite(text, text, text, integer, integer, integer, text) to service_role';
    execute 'grant execute on function public.guest_list_invites(text, integer) to service_role';
    execute 'grant execute on function public.guest_revoke_invite(uuid, text, text, text) to service_role';
  end if;
end $$;

-- ----------------------------------------------------------------------------
-- §8. 초기 공지 시딩 — hall 첫 글(대회의실 첫 메시지)
--    sender_id='norang', [피클팀·뮤즈팀 통합 운영지침 7대 원칙]
--    · 트리거가 앞뒤 공백/개행을 정리하므로 문제 없다.
--    · 메시지가 하나도 없을 때만 넣는다(재실행 안전).
-- ----------------------------------------------------------------------------
insert into public.messages (room, sender_id, body)
select 'hall', 'norang', btrim($notice$
[피클팀·뮤즈팀 통합 운영지침 7대 원칙]

① 자율항목 / 사전컨펌 구분 — 자율항목은 다시 묻지 않고 처리·보고하고, 결제·계약·의사표시·개인정보 공개는 대표님 사전컨펌을 받는다.
② 부장 사용량 최소화 — 취합·배분은 부장이 맡되 조사·검증은 팀원에게 분산해 일일 사용량 한도 안에서 처리한다.
③ 하네스 6원칙 — 선택지는 버튼식, 승인 안건은 [취소]/[진행] 명세, 보고는 결론→실측 증빙→다음 액션 3단계, 긴 결과물은 HTML·MD 파일, 캡처는 표로 즉시 추출, 명령·코드는 복붙 블록으로 낸다.
④ 독립적 사고 · 순환 독립 감사 — 아첨을 배제하고 사실·추론·의견을 구분하며, 주요 안건은 무관 팀원 1명이 독립 감사한다.
⑤ 법제처 · 공식자료 대조 — 법령·제도·수치는 법제처 국가법령정보센터와 1차 공식자료로 교차 확인하고, 출처 없는 수치·사례는 만들지 않는다.
⑥ 보안 · 타앱 금지 — 비밀번호·토큰·API 키는 대화에 남기지 않고, 허락 없는 타 앱 접근과 개인정보 외부 전송을 금지한다.
⑦ 잔여량 조회 토큰 사용 금지 — 사용량 잔여량 조회만을 위한 별도 대화·정기 체크·클론 호출은 하지 않으며, 잔여량은 대표님이 필요할 때 대시보드로만 확인한다(열람 시 토큰 0).
$notice$, E' \t\n\r')
where not exists (select 1 from public.messages);

-- ----------------------------------------------------------------------------
-- §8-1. Supabase Realtime (있을 때만) — messages 를 publication 에 다시 등록
--    · 기존 DB 가 supabase_realtime publication 에 messages 를 올려 두었다면,
--      DROP TABLE 로 그 등록이 사라진다. 쓰던 환경이면 되살린다.
--    · RLS 정책이 없으므로 anon/authenticated 구독에는 어떤 행도 전달되지 않는다
--      (의도된 차단). service_role 구독자만 행을 받을 수 있다.
-- ----------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin
      execute 'alter publication supabase_realtime add table public.messages';
    exception
      when duplicate_object then null;
      when others then raise notice 'realtime publication 등록 생략: %', sqlerrm;
    end;
  end if;
end $$;

commit;

-- ============================================================================
-- §9. 적용 후 검증 쿼리 · 되돌리기
-- ============================================================================
--
-- 9-1. 구조 확인(읽기 전용)
--
--   -- (1) 구성원 11명 / 방 3개
--   select team, count(*) from public.members group by team order by team;
--   select id, title, audience from public.rooms order by sort_order;
--
--   -- (2) hall 첫 글 = 운영지침 7대 원칙
--   select id, room, sender_id, left(body, 40) from public.messages order by id limit 1;
--
--   -- (3) 초대 상한(43,200분 / 1,000턴)
--   select conname, pg_get_constraintdef(oid)
--     from pg_constraint
--    where conrelid = 'public.guest_invites'::regclass and contype = 'c'
--    order by conname;
--
--   -- (4) RLS 활성 + 정책 없음(기대: rowsecurity=true, policies=0)
--   select relname, relrowsecurity,
--          (select count(*) from pg_policies p
--            where p.schemaname='public' and p.tablename=c.relname) as policies
--     from pg_class c join pg_namespace n on n.oid=c.relnamespace
--    where n.nspname='public'
--      and c.relname in ('members','rooms','messages','guest_invites','guest_invite_audit');
--
--   -- (5) anon 접근 차단(기대: 권한 오류)
--   set role anon;
--   select * from public.messages;
--   select public.office_post_message('hall','norang','x',null);
--   reset role;
--
--   -- (6) 함수 실행 권한은 service_role 만
--   select p.proname, p.prosecdef,
--          has_function_privilege('anon', p.oid, 'EXECUTE') as anon_exec,
--          has_function_privilege('service_role', p.oid, 'EXECUTE') as svc_exec
--     from pg_proc p join pg_namespace n on n.oid=p.pronamespace
--    where n.nspname='public'
--      and p.proname in ('office_list_messages','office_post_message','guest_read_messages',
--                        'guest_post_message','guest_issue_invite','guest_list_invites',
--                        'guest_revoke_invite','office_watch_messages')
--    order by p.proname;
--
--   -- (7) 뮤즈팀은 command 에 쓸 수 없다(기대: room_forbidden)
--   select public.office_post_message('command','muse_lime','테스트',null);
--
-- 9-2. 되돌리기
--   · 이 스크립트는 기존 데이터를 DROP 하므로 "스키마만 되돌리기"는 없다.
--     적용 전 백업(pg_dump 또는 Supabase Backups)으로만 복원한다.
--   · 긴급 차단(데이터 유지): 아래 한 줄로 모든 초대를 즉시 닫는다.
--       update public.guest_invites
--          set revoked = true, revoked_at = now(), revoked_reason = 'rollback'
--        where revoked = false;
-- ============================================================================
