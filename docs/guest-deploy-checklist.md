# AI 오피스 11인 통합 대회의실 — 배포·검증 체크리스트

- **대상 프로젝트**: Supabase `ekadpdvatkfrakdzxzpm` (`https://ekadpdvatkfrakdzxzpm.supabase.co`) / GitHub `yellow-ceo/ai-office` (GitHub Pages)
- **라이브**: `https://yellow-ceo.github.io/ai-office/` (메인) · `https://yellow-ceo.github.io/ai-office/guest.html#token=gi_...` (뮤즈팀)
- **산출물**: `supabase/migrations/01_reset_11member_schema.sql`, `supabase/functions/ai-office-proxy/index.ts`, `supabase/functions/guest-bridge/index.ts`, `index.html`, `guest.html`
- **주의**: ②단계는 **비가역 초기화**입니다. ①백업 없이 진행하지 않습니다.

---

## 1단계: 기존 데이터 백업

1. Supabase Management API `POST /v1/projects/ekadpdvatkfrakdzxzpm/database/query` 또는 SQL Editor에서 `messages`·`guest_invites`·`guest_invite_audit` 전체를 JSON으로 덤프해 로컬에 보관합니다.
2. 백업 파일의 건수를 기록합니다(2026-12-13 실행분: messages 176건, guest_invites 2건, guest_invite_audit 5건).

## 2단계: DB 초기화 스크립트 실행

1. `01_reset_11member_schema.sql` 전체를 SQL Editor(postgres 롤)에서 **1회** 실행합니다(내부 `begin … commit`, 오류 시 전체 롤백).
2. 적용 후 읽기 전용 검증(§9-1)을 실행합니다.

| 확인 | 기대 결과 |
| --- | --- |
| `select count(*) from members` | 11 (exec 1 / pickle 5 / muse 5) |
| `select count(*) from rooms` | 3 (`hall` audience=all, `command`·`lounge` audience=pickle) |
| `select id, room, sender_id from messages` | 1건 — id=1, `hall`, `norang`, 본문이 `[피클팀·뮤즈팀 통합 운영지침 7대 원칙]` |
| `v_room_roster` | hall 11명 / command·lounge 각 6명(뮤즈팀 없음) |
| 5개 테이블 `relrowsecurity` / `pg_policies` | `true` / 0개(정책 없음 = 기본 거부) |
| RPC 8종 권한 | `has_function_privilege('anon', …)` = false, `service_role` = true |
| `set role anon; select * from messages;` | 권한 오류 |

## 3단계: Edge Function 2종 배포

```sh
# 배포 폴더: supabase/functions/<slug>/index.ts
supabase functions deploy ai-office-proxy --project-ref ekadpdvatkfrakdzxzpm --no-verify-jwt
supabase functions deploy guest-bridge   --project-ref ekadpdvatkfrakdzxzpm --no-verify-jwt
```

1. 두 함수 모두 **Enforce JWT Verification = OFF** (게이트웨이 JWT 대신 함수가 자체 검증).
2. 시크릿이 그대로 유지되는지 이름만 확인합니다(값은 조회·기록하지 않음): `ADMIN_SECRET`, `OFFICE_PASSCODE`, `TOKEN_SECRET`, `WATCH_SECRET`, `ALLOWED_ORIGINS`.
   - `ADMIN_SECRET`은 초대 관리용 관리자 키입니다. 비어 있으면 `OFFICE_PASSCODE`(16자 이상)로 대체되고, 둘 다 없으면 관리자 기능은 503 `admin_disabled`로 닫힙니다.
3. `SUPABASE_URL` / `SUPABASE_SERVICE_ROLE_KEY`는 런타임이 자동 주입합니다(별도 등록 불필요).

## 4단계: 프론트 반영

1. `index.html`·`guest.html`·`supabase/**`·`docs/**`를 커밋·푸시합니다.
2. 대화 저장소는 정적 호스트가 아니라 Supabase이므로, DB·함수(2·3단계)를 먼저 반영한 뒤 프론트를 배포해야 잠금 해제 후 화면이 빈 상태로 뜨지 않습니다.
3. Pages 반영(빌드 완료)까지 확인한 뒤 5단계로 갑니다.

## 5단계: 실서버 스모크 테스트

| 테스트 | 방법 | 기대 결과 |
| --- | --- | --- |
| 함수 상태 | `GET /functions/v1/guest-bridge/health`, `GET /functions/v1/ai-office-proxy/health` | 200, `room:"hall"`, `room_set:["hall","command","lounge"]` |
| 관리자 인증 | 틀린 `x-admin-secret` / 헤더 없음으로 `POST /admin/invite` | 401 `unauthorized` |
| 테스트 초대 발급 | 올바른 `x-admin-secret`으로 `POST /admin/invite` | 201, `token` 1회 반환, `expires_at` = 발급 + ttl |
| 게스트 읽기 | `GET /guest/read` (`Authorization: Bearer gi_…`) | 200, 초기 공지 1건, `room.member_id` = 초대 멤버 |
| 킬스위치 | `POST /admin/invite/revoke` 후 같은 토큰으로 read/post | 200 `revoked_count:1` → 이후 read/post 모두 **403 `invite_revoked`** |
| 잠금 게이트 | 브라우저에서 라이브 URL 열기 → 비밀번호 입력 | 잠금 해제, 11명 멤버 패널 + 초기 공지(id=1) 표시 |
| 실사용 토큰 | 뮤즈팀 5명용 초대 발급(`ttl_minutes` ≤ 43200, `max_turns` ≤ 1000) | 각 토큰 `GET /guest/read` 200 |

> 발급된 실제 토큰·전용 URL은 저장소에 올리지 않습니다. 초대 링크는 토큰을 포함하므로 반드시 별도 채널로만 전달합니다.

## 긴급 차단 (데이터 유지)

```sql
update public.guest_invites
   set revoked = true, revoked_at = now(), revoked_reason = 'rollback'
 where revoked = false;
```
