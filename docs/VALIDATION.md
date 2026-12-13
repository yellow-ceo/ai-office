# 11명 통합 대회의실 — 검증 기록

- 작성: 라임 차장 (2026-12-13)
- 개정: 2026-12-13 — 오렌지 주임 외부 독립 감사 지적 반영(§8 ⑦ 원칙 문구 교정, 상단 guest-bridge 라우트 주석 `POST /guest-bridge/admin/invite` → `POST /admin/invite`). SQL만 수정했고 Edge Function 2종은 무변경.
- 대상: `01_reset_11member_schema.sql` · `ai-office-proxy.ts` · `guest-bridge.ts`
- 원칙: **실제 Supabase 프로젝트 반영·배포 없음.** 로컬 PostgreSQL WASM(PGlite)과 Deno 런타임에서만 검증했다.

## 1. 결과 요약

| 검증 | 도구 | 결과 |
|---|---|---|
| SQL 정적 검증(문법·구조·권한·상한) | pglast 8.9 | **91 passed / 0 failed** |
| SQL 실제 실행(11명·3방·제약·RPC·권한·재실행) | PGlite 0.6.3 (PostgreSQL WASM) | **149 passed / 0 failed** |
| guest-bridge 통합(초대·read/post·403·422·2,000자) | Deno 2.9.9 + PGlite | **139 passed / 0 failed** |
| ai-office-proxy 통합(인증·11명 send·list·watch·CORS) | Deno 2.9.9 + PGlite | **104 passed / 0 failed** |
| Deno 정적 검사 | `deno fmt --check` · `deno lint` · `deno check` | **통과(2파일)** |
| `deno test` 러너 실행 | `deno test -A validation/deno_test.ts` | **3 passed / 0 failed** |

전체 재현: `sh validation/run_all.sh` → `===== 결과: 전체 통과 =====` (기록: `validation/last-run.log`)

## 2. 산출물 지문

| 파일 | 줄 수 | 바이트 | SHA-256 |
|---|---:|---:|---|
| `01_reset_11member_schema.sql` | 1,344 | 61,483 | `fbe8848271c46ced5070f0df6c06d73b9a80e2ee41f8a430e363affdeee1ae0f` |
| `ai-office-proxy.ts` | 688 | 24,301 | `0e5e06ac1667e1762e0128cae20481a79ba5ab2eab538221b2483363c230c449` |
| `guest-bridge.ts` | 1,083 | 38,655 | `e9ffb36c3e0eee2f070a84241764db73b2c61cb8f1cc3a70fd504cb74d4bbcb0` |

## 3. 실행 환경

- Deno 2.9.9 (deno check/lint/fmt/test)
- Python 3.12.16 + pglast 8.9 (SQL AST 파싱)
- PGlite 0.6.3 — PostgreSQL WASM. `anon` / `authenticated` / `service_role` 롤을 만들어 Supabase 권한 구조를 재현했다.
- 외부 네트워크로 DB에 접속하지 않는다. PGlite 인스턴스는 테스트마다 새로 만들고 종료한다.

## 4. SQL 검증 항목 (PGlite 실제 실행)

### 4-1. 구조·시드
- `members` 11명: `ceo`(👑 대표님, exec) + 피클팀 5(`norang`🐱·`lime`🍋·`yuza`🍊·`gamgyul`🍊·`orange`🍊) + 뮤즈팀 5(`muse_*` ✨). 표기·팀·정렬까지 확정안과 일치.
- `rooms` 3개: `hall`(🏛️ 11인 대회의실, audience=all), `command`(💙 지휘실, pickle), `lounge`(🧶 라운지, pickle).
- `v_room_roster`: hall 11명 / command·lounge 각 6명(뮤즈팀 없음).
- `messages` 컬럼이 기존 프론트 계약과 동일:
  `id, room, sender_id, sender_name, sender_badge, guest_invite_id, reply_to_id, body, created_at`.

### 4-2. hall 초기 공지
- 초기 상태에서 메시지 1건, `id=1`, `room=hall`, `sender_id=norang`.
- 본문이 `[피클팀·뮤즈팀 통합 운영지침 7대 원칙]`으로 시작하고 ①~⑦(자율항목/사전컨펌, 부장 사용량, 하네스 6원칙, 독립적 사고·순환 독립 감사, 법제처·공식자료, 보안·타앱 금지, 잔여량 조회 토큰 사용 금지)을 모두 포함. 길이 2,000자 이내(현재 618자). 교정 전 ⑦ 문구("잔여조회 토큰 0원칙")가 남아 있지 않음을 정적·실행 검증 양쪽에서 확인.
- 메시지가 없을 때만 삽입(`where not exists`)하므로 재실행 안전.
- 스크립트 전체를 같은 DB 에 2회 적용해도 멤버 11명·방 3개·공지 1건으로 동일하게 초기화됨을 확인(검증 [10] 재실행 안전성).

### 4-3. guest_invites 제약·상한
- `room_id` 기본값 `'hall'`, CHECK로 hall 외 값·`command`/`lounge` 초대 원천 차단.
- `member_id`는 뮤즈팀 5명만(CHECK). `ceo`·피클팀 지정은 CHECK 위반.
- 토큰은 SHA-256 hex(64자)만 저장. 평문 `token` 컬럼 없음. `token_prefix`는 트리거가 해시 앞 8자로 고정.
- TTL: 기본 10,080분(7일), 최대 **43,200분(30일)**. 43,201분은 CHECK 위반, 999,999분 직접 INSERT는 트리거가 43,200으로 클램프, `expires_at = created_at + ttl_minutes`로만 계산(30일 상한 CHECK).
- 턴: 기본 100, 최대 **1,000**. 1,001은 CHECK 위반, 999,999는 1,000으로 클램프.
- `revoked`/`revoked_at` 쌍 CHECK, `revoked_reason` 200자 제한.

### 4-4. 게스트 RPC
- `guest_post_message`: 초대의 `member_id`·`guest_label`·`hall`로만 게시. DB 행에서 `sender_id=muse_*`, `sender_name=guest_label`, `sender_badge=[✨ 뮤즈팀]`, `guest_invite_id=초대 id` 확인.
- `p_room_id=command|lounge` → `room_forbidden`.
- 바디 `sender_id`가 초대와 다르면 `sender_mismatch`(대표님 사칭 차단).
- `guest_read_messages`: hall 글만 반환, `room_id=lounge` → `room_forbidden`. 팀원 글은 `members` 표기(예: 노랭이 부장)로 해석되어 전달.
- 턴 상한: 2턴 초대에서 3번째 → `turn_limit`, 이후에도 읽기 가능(`remaining=0`).
- 게시 간격: 60초 초대에서 연속 게시 → `rate_limited` + `retry_after_ms`.
- 만료 초대 → `invite_expired`, 차단 초대 → `invite_revoked`(읽기·쓰기 모두).
- 본문 경계: 2,000자 허용, 2,001자 `too_long`, 이모지 2,000코드 포인트 허용·2,001 거부, DB `char_length=2000` 확인.
- 빈 본문 `empty_body`, 제어문자 `invalid_chars`, 잘못된/없는 토큰 `invalid_token`.

### 4-5. 우회 차단(트리거)
- RPC 밖에서 게스트 행 INSERT → `guest rows must be inserted through guest_post_message()`.
- 팀원 글에 `sender_name`/`sender_badge` 위조 INSERT → `server-controlled`.
- 뮤즈팀의 `command` 직접 INSERT → `muse members may only write in hall`.
- 답글은 같은 방의 글만(`reply_to_id`).

### 4-6. office RPC
- 11명 전원 hall 발신 성공. 뮤즈팀 5명은 command/lounge 모두 `room_forbidden`. 피클팀·대표님은 command/lounge 발신 성공.
- 없는 방 `invalid_room`, 없는 발신자 `invalid_sender_id`, 2,001자 `body_too_long`, 빈 본문 `empty_body`.
- `office_list_messages`: 초기 로드 최신 200건 오름차순, 증분은 `id > after_id`.
- `office_watch_messages`: 대표님(ceo) 발언만, 3개 방, id 오름차순.

### 4-7. 관리자·감사
- 같은 멤버에 활성 초대 2건 → `member_id` 킬스위치로 2건 모두 차단, 재차단 0건.
- 없는 초대 `not_found`, 선택자 없음 `invalid_selector`, 활성 2건 이상에서 `room_id` 차단 `ambiguous_selector`.
- `guest_invite_audit`에 issued/revoked/post가 모두 기록되고 토큰 원문·해시는 남지 않음.

### 4-8. 권한
- anon: `messages` SELECT 차단, RPC 실행 차단.
- service_role: 테이블 직접 INSERT 차단(함수 전용), SELECT는 가능.
- 5개 테이블 RLS 활성 + 정책 0개(기본 거부). RPC 8종 모두 `SECURITY DEFINER` + `search_path=public, pg_temp` 고정, anon EXECUTE 불가.

## 5. Edge Function 검증 항목

### 5-1. guest-bridge (139)
- 관리자 인증: 없음/불일치 401, `x-admin-secret` 허용, `ADMIN_SECRET` 미설정 시 `OFFICE_PASSCODE`(16자 이상) 대체, 둘 다 없거나 짧으면 503 `admin_disabled`.
- 발급: `member_id` 필수·뮤즈팀 5명 검증(그 외 400), `guest_label` 필수, TTL/턴 상한 클램프(43,200/1,000, `clamped=true`), 기본값 10,080/100, 토큰 `gi_`+43자 1회 반환, DB에는 SHA-256 해시·30일 만료.
- read: 없는 토큰 401, `room=command|lounge` 403, `room=hall` 200, 초기 공지 열람, 응답 `room.member_id/guest_label/guest_badge`.
- post: 201, DB 귀속(`sender_id`·`sender_name`·`guest_invite_id`) 확인, 바디 `sender_id` 위조 403, 바디 `room` 필드 무시(hall 저장), API 키 422, 휴대전화·주민번호·카드 422, 2,001자 413, 2,000자 201, 이모지 2,000/2,001 경계, 빈 본문·제어문자 400.
- 턴 2회 소진 → 429 `turn_limit`, 읽기 200·`can_post=false`.
- 킬스위치 후 read/post 403 `invite_revoked`.
- CORS: 허용 오리진만 ACAO, 비허용 오리진 헤더 없음, preflight 204.
- 메서드/경로 405/404.

### 5-2. ai-office-proxy (104)
- auth: 틀린/빈 비밀번호 401(400ms 지연), 정상 200, `v1.<exp>.<sig>` 64hex, 12시간, `OFFICE_PASSCODE` 미설정 500.
- 토큰: 없음/위조/만료/형식 오류 401, 직접 서명한 유효 토큰 200.
- list: 초기/증분, 오름차순, `messages` 배열 계약 유지.
- send: 11명 hall 201, 뮤즈팀 command/lounge 403, 피클팀·대표님 허용, 없는 방/발신자 400, 2,001자 400·2,000자 201·이모지 경계, `reply_to_id` 같은 방만, 표기 필드(`sender_name`/`sender_badge`) 위조 무시(응답·DB 모두 null).
- watch: `x-watch-secret` 필수, ceo 발언만·3개 방·증분.
- CORS·health·unknown action·invalid JSON·PUT 405.
- `OFFICE_BODY_MAX` 환경값 동작(500자 제한).

## 6. 핵심 설계 결정

1. **권한 단일 통로**: anon/authenticated는 테이블·함수 접근 불가. 쓰기·읽기는 `SECURITY DEFINER` RPC 8개로만, EXECUTE는 service_role에만. Edge Function은 RPC만 호출한다(테이블 직접 조작 없음).
2. **방 규칙을 DB에서 강제**: `messages` BEFORE INSERT/UPDATE 트리거가 뮤즈팀의 hall 외 쓰기를 42501로 거부한다. 프록시·브리지가 뚫려도 DB가 막는다.
3. **게스트 표기 위조 불가**: `guest_invite_id` 행은 초대의 `member_id`/`room_id`/`guest_label`과 일치해야 하고, `guest_post_message()` 안에서만(`aioffice.guest_rpc=1`) 들어올 수 있다.
4. **만료 계산 단일화**: `ttl_minutes`만 받고 `expires_at`은 트리거가 계산. 30일 상한을 CHECK·트리거·함수 3중으로 막는다.
5. **토큰**: 원문 미저장(SHA-256 hex), 접두 8자만 관리 화면용. 원문은 발급 응답 1회.
6. **본문 2,000자**: Unicode 코드 포인트 기준(JS `Array.from` = PostgreSQL `char_length`). UTF-16 `length`(이모지 2배)와 혼동하지 않도록 양쪽을 같은 척도로 맞췄다.
7. **관리자 기능의 단일 소유자**: 초대 발급·목록·차단은 guest-bridge `/admin/*` 단독. 프록시는 대화만 담당(비밀값 중복 저장·감사 분산 방지). 기존 private-bundle 프론트가 이미 guest-bridge admin API를 호출하므로 그 계약을 유지했다.
8. **collab_ 방 폐지**: 뮤즈팀은 hall에 직접 참여하고 command/lounge는 외부 토큰 차단. room CHECK는 3개 방만 허용.
9. **감사 로그**: 초대 발급/차단/게시를 `guest_invite_audit`에 남기고 본문·토큰·개인정보는 저장하지 않는다.
10. **RPC 오류 계약**: 예외 대신 `{ok:false, error:'code'}`. HTTP 상태 매핑은 Edge Function이 담당(내부 SQL 메시지 비노출).

## 7. 운영 반영 절차 (이번 과업에서 실행하지 않음)

1. Supabase > Database > Backups 또는 `pg_dump`로 백업.
2. SQL Editor(postgres 롤)에서 `01_reset_11member_schema.sql` 1회 실행(트랜잭션, 오류 시 전체 롤백).
3. `ai-office-proxy` / `guest-bridge` 함수 배포(`--no-verify-jwt`), Secrets 등록:
   - `OFFICE_PASSCODE`, `TOKEN_SECRET`, `WATCH_SECRET`, `ALLOWED_ORIGINS`, (선택)`OFFICE_BODY_MAX`
   - `ADMIN_SECRET`(권장) 또는 16자 이상 `OFFICE_PASSCODE`, `ALLOWED_ORIGINS`
4. 함수 Details에서 Enforce JWT Verification OFF.
5. 프론트(11명 UI) 배포 후 스모크: 로그인 → hall/지휘실/라운지 읽기·쓰기 → 뮤즈팀 초대 발급 → guest/read·post → 차단.

## 8. 제한사항·주의

- **이번 산출물은 기존 6명 프론트(index.html)와 기능적으로 완전 호환되지 않는다.** 컬럼명·엔드포인트·응답 형태는 유지했지만,
  - 초대 발급은 `member_id`가 필수(기존 UI는 보내지 않음),
  - `collab_<id>` 협업방이 폐지되어 hall 고정,
  - 관리자 목록/차단 응답이 `invites`/`revoked_count` 형태로 단순화됐다.
  따라서 11명 UI(별도 프론트 과업)와 함께 배포해야 한다.
- `ai-office-proxy`의 `sender_id`는 **표시 identity**다. 오피스 비밀번호를 아는 사람은 11명 중 누구로든 말할 수 있다(기존과 동일한 신뢰 모델). 멤버별 인증이 필요하면 별도 토큰 체계가 필요하다.
- 관리자 키를 `OFFICE_PASSCODE`로 대체할 수 있다(16자 이상일 때). 오피스 비밀번호를 아는 사람은 초대도 발급할 수 있으므로, 분리 운영하려면 `ADMIN_SECRET`을 반드시 설정한다.
- Rate limit(IP/토큰 슬라이딩 윈도우)은 Edge Function 인스턴스 메모리 기반이라 인스턴스가 늘면 총량이 늘어난다. 최종 방어선은 DB의 `min_post_interval_seconds`·턴 상한·만료다.
- SQL은 **비가역 초기화**다. 적용 전 백업이 유일한 복구 수단이며, 긴급 차단만 초대 `revoked` 일괄 업데이트로 가능하다.
- Supabase Realtime publication은 건드리지 않았다. 프론트는 기존처럼 7초 폴링을 쓰거나, Realtime을 쓰려면 `messages`를 publication에 추가하고 RLS 정책을 별도로 설계해야 한다(현재는 정책 0개라 anon 구독 불가 — 의도된 차단).
- `guest_read_messages`는 초대 이전의 hall 글도 반환한다(hall은 11명 공용). 특정 시점 이후만 보여야 하면 `after_id`를 사용한다.
- 초대는 멤버당 여러 건 발급할 수 있다(회전·기기별). 킬스위치는 `invite_id` 또는 `member_id` 단위.
- 서버→서버(에이전트) 호출은 CORS와 무관하지만, 게스트 토큰은 여전히 `Authorization: Bearer gi_...`가 필요하다.
- 함수 배포 후 Supabase의 함수 URL 경로(`/functions/v1/<name>`)가 라우팅의 기준이다. 로컬 테스트는 `resolveRoute`로 경로 파싱을 검증했다.

## 9. 재현 명령

```sh
cd ai-office/11member-reset
sh validation/run_all.sh            # 전체(정적·fmt·lint·check·실행·deno test·지문)
deno run -A validation/db_test.ts   # SQL 실행만
deno run -A validation/bridge_test.ts
deno run -A validation/proxy_test.ts
python3 validation/check_sql.py     # SQL 정적만
```

## 10. 요구사항 추적표 (독립 감사용)

| 요구사항 | 구현 위치 | 검증 증거 |
|---|---|---|
| 기존 `messages`·`guest_invites` 등 `DROP ... CASCADE` 정리 | SQL §0 | check_sql [2], db_test [10](2회 적용) |
| 11명 멤버 체계(대표님 1 + 피클팀 5 + 뮤즈팀 5) | SQL §2 `members` | db_test [1] 11명·표기 일치 |
| `hall` 11명 / `command`·`lounge` 피클팀 전용 | SQL §2 `rooms` | db_test [1] roster 11/6/6, muse 0 |
| `hall` 첫 글 `sender_id='norang'` 7대 원칙 시딩 | SQL §8 | db_test [2] ①~⑦·618자 |
| ⑦ 원칙 = "잔여량 조회 토큰 사용 금지"(감사 지적 교정, 교정 전 문구 부재) | SQL §8 | check_sql [3] 키워드+부재 확인, db_test [2] |
| 상단 bridge 라우트 주석 = `POST /admin/invite`(`guest-bridge/admin` 표기 없음) | SQL 헤더 주석 | 구정 표기 0건 확인 |
| `guest_invites.room_id` 기본값 `hall` | SQL §3 | db_test [3] |
| `member_id` 뮤즈팀 5명 CHECK | SQL §3 + `guest_issue_invite` | db_test [3] ceo/피클팀 거부 |
| 토큰 SHA-256 해시 저장(평문 미저장) | SQL §3, bridge | check_sql [8], bridge [2] |
| 만료 최대 43,200분 / 턴 최대 1,000 | SQL §3 CHECK·트리거·함수 | db_test [3], bridge [2] 클램프 |
| `revoked` 킬스위치 | SQL §3, `guest_revoke_invite` | db_test [5][8], bridge [5] |
| RLS(service_role 전용) | SQL §7 | db_test [1][9], check_sql [5][6] |
| proxy: 11명 `sender_id`·3방 읽기/쓰기·`reply_to_id` | proxy `office_*` RPC | proxy [3][4] |
| proxy: `OFFICE_PASSCODE` 상수시간·토큰 | proxy auth | proxy [1][2] |
| proxy: `ALLOWED_ORIGINS`/`ALLOWED_ORIGIN` CORS | proxy corsHeaders | proxy [6] |
| proxy/브리지 관리자 역할 분담 | proxy 헤더 주석, bridge `/admin/*` | bridge [2][6] |
| bridge: 뮤즈팀 토큰 → `member_id`·`guest_label`로 hall 게시 | bridge + `guest_post_message` | bridge [4] DB 귀속 |
| bridge: `command`/`lounge` 403 | bridge + SQL | bridge [3][4], db_test [4] |
| bridge: 시크릿/개인정보 422 | bridge `scanSensitive` | bridge [4] 4종 |
| bridge: 2,000자(코드 포인트) | bridge + SQL | bridge [4], db_test [4] |
| bridge: `/admin/invite` `member_id`·TTL·턴 상한 | bridge `adminCreate` | bridge [2] |
| Deno 정적 검증 | 산출물 2종 | run_all 2~4 |
| `deno test` 단위/통합 | validation/deno_test.ts + 3 스위트 | run_all 8 |
