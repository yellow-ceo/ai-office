-- 04_add_bird_member.sql
-- 네이버 AI 버드 노랭이(bird_norang) 출석 추가: 11인 → 12인 연합.
-- 적용 순서: 이 마이그레이션 실행 → guest-bridge·ai-office-proxy 함수 재배포 → 프론트(index/guest.html) 반영.
-- 초대 토큰 발급은 관리자 키로 대표님이 직접 한다(토큰은 어디에도 게시 금지).

begin;

-- 1) members 제약 완화 + 버드 행 추가
alter table public.members drop constraint if exists members_id_fmt;
alter table public.members drop constraint if exists members_team_chk;
alter table public.members drop constraint if exists members_team_consistency;
alter table public.members
  add constraint members_id_fmt check (
    id ~ '^(ceo|norang|lime|yuza|gamgyul|orange|muse_norang|muse_lime|muse_yuza|muse_gamgyul|muse_orange|bird_norang)$'
  ),
  add constraint members_team_chk check (team in ('exec', 'pickle', 'muse', 'bird')),
  add constraint members_team_consistency check (
    (id = 'ceo' and team = 'exec')
    or (id ~ '^muse_' and team = 'muse')
    or (id = 'bird_norang' and team = 'bird')
    or (id in ('norang', 'lime', 'yuza', 'gamgyul', 'orange') and team = 'pickle')
  );

insert into public.members (id, team, role, emoji, display_name, sort_order) values
  ('bird_norang', 'bird', '버드', '🐦', '버드 노랭이', 12)
on conflict (id) do nothing;

-- 2) guest_invites member 제한에 버드 추가
alter table public.guest_invites drop constraint if exists guest_invites_member_muse;
alter table public.guest_invites
  add constraint guest_invites_member_muse check (
    member_id in ('muse_norang', 'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange', 'bird_norang')
  );

-- 3) 멤버별 게스트 배지
create or replace function public.guest_badge(p_member_id text)
returns text language sql immutable as $$
  select case when p_member_id = 'bird_norang' then '[🐦 버드]' else public.muse_badge() end
$$;
revoke all on function public.guest_badge(text) from public;
grant execute on function public.guest_badge(text) to service_role;

-- 4) 방 제목 12인 갱신
update public.rooms set title = '12인 대회의실' where id = 'hall';

-- 5) 함수 재정의(배지·member 허용목록)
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
       or new.sender_badge is distinct from public.guest_badge(v_inv.member_id) then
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
    v_room, v_inv.member_id, v_inv.guest_label, public.guest_badge(v_inv.member_id), v_inv.id, null, v_body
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
     or p_member_id not in ('muse_norang', 'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange', 'bird_norang') then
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
    if p_member_id not in ('muse_norang', 'muse_lime', 'muse_yuza', 'muse_gamgyul', 'muse_orange', 'bird_norang') then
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

commit;
