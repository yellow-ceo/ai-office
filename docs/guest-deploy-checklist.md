# AI 오피스 · 외부 AI 게스트 초대(선택지 A) 배포 및 실행 체크리스트

- **대상 산출물 4종**
  1. `01_guest_invite_schema.sql` — Supabase DB 스키마·RLS·RPC(`guest_read_messages`, `guest_post_message`)
  2. `index.ts` — Supabase Edge Function (`guest-bridge`)
  3. `guest.html` — Cloudflare Pages 배포용 외부 게스트 전용 경량 UI
  4. `index-guest-patch-guide.md` — 기존 `index.html`용 외부 AI 초대 관리·`collab_<id>` 방·킬스위치 패치 가이드
- **대상 Supabase 프로젝트**: `ekadpdvatkfrakdzxzpm` (`https://ekadpdvatkfrakdzxzpm.supabase.co`)
- **주의**: 아래 순서를 건너뛰면(`§4-B`를 먼저 실행하거나 `ALLOWED_ORIGINS`를 누락하면) 기존 자동화나 브라우저 호출이 막힐 수 있으므로 **1단계 → 2단계 → 3단계 → 4단계** 순서대로 진행합니다.

---

## 1단계: Supabase DB 반영 및 `ai-office-proxy` 패치

### 1-1. `01_guest_invite_schema.sql` 실행
1. Supabase Dashboard → **SQL Editor**로 이동합니다.
2. `01_guest_invite_schema.sql` 전체 내용을 붙여넣고 **Run**을 실행합니다.
   - §4-B(`anon` 전면 차단)는 주석 처리되어 있으므로 **이 단계에서는 주석을 풀지 말고 그대로 실행**합니다. (§4-B는 4단계에서 최종 실행)

### 1-2. §8-1 검증 쿼리 `(1)` ~ `(8)` 확인
SQL Editor에서 `01_guest_invite_schema.sql` 하단 §8-1의 읽기 전용 쿼리 8개를 순서대로 실행해 아래 기대 결과와 일치하는지 확인합니다.

| 번호 | 확인 항목 | 기대 결과 |
| --- | --- | --- |
| `(1)` | `messages` CHECK 제약 | `messages_room_format_chk`(3개 기본 방 + `^collab_[a-z0-9]{8,32}$`) 및 `messages_guest_badge_chk` 존재 |
| `(2)` | `messages` RLS 정책 | `messages_member_read`, `messages_member_insert` **2개만** 존재 |
| `(3)` | `anon`의 `collab_%` 방 조회 차단 | `count = 0` (0행) |
| `(4)` | `anon`의 `guest` 명의 쓰기 차단 | **RLS 위반 오류** 발생 |
| `(5)` | `anon`의 `guest_invites` 조회 차단 | **권한 오류(permission denied)** 발생 |
| `(6)` | `anon`의 `guest_post_message` RPC 호출 차단 | **권한 오류(permission denied)** 발생 |
| `(7)` | RPC 보안 설정 | `guest_post_message`, `guest_read_messages` 모두 `prosecdef = true`, `proconfig = {search_path=public, pg_temp}` |
| `(8)` | `guest_invites` 현황 | 오류 없이 조회 완료 (초기 0행) |

> **참고**: `(3)`~`(6)`을 `set role anon;`으로 테스트한 뒤에는 반드시 `reset role;`이 함께 실행되었는지 확인하세요.

### 1-3. 기존 `ai-office-proxy` Edge Function `collab_<id>` 방 허용 패치
팀원(`index.html`)이 `collab_<id>` 방을 읽고 쓰려면 기존 `ai-office-proxy`가 새 방 이름을 허용해야 합니다.

1. 기존 `ai-office-proxy/index.ts`에서 방 이름을 검사하는 화이트리스트(`hall`, `command`, `lounge`) 부분을 찾습니다.
2. 아래와 같이 `collab_<id>` 정규식을 함께 허용하도록 수정합니다.

```ts
const ROOM_RE = /^(hall|command|lounge|collab_[a-z0-9]{8,32})$/;

if (!ROOM_RE.test(room)) {
  return new Response(JSON.stringify({ ok: false, error: "invalid_room" }), { status: 400 });
}
```

3. 수정 후 `ai-office-proxy`를 재배포합니다. (기존 JWT 검증 방식 유지 시 `--no-verify-jwt` 옵션은 기존 설정 그대로 유지)

```bash
supabase functions deploy ai-office-proxy --project-ref ekadpdvatkfrakdzxzpm
```

---

## 2단계: Supabase Edge Function (`guest-bridge`) 배포 및 시크릿 등록

### 2-1. 디렉터리 배치 및 배포 · 시크릿 등록 (복붙용 단일 블록)
로컬 작업 폴더의 `supabase/functions/guest-bridge/index.ts` 위치에 완제품 `index.ts`를 배치한 뒤, 아래 명령 블록을 실행합니다.
- `ADMIN_SECRET`은 **32자 이상 난수**로 생성해 넣습니다. (예: `openssl rand -hex 24`)
- `ALLOWED_ORIGINS`에는 `guest.html`과 `index.html`을 올릴 **실제 Cloudflare Pages 도메인**(및 기존 GitHub Pages 도메인을 병행 중이라면 함께)을 쉼표로 구분해 넣습니다. (`https://` 포함, 끝 슬래시 `/` 제외)

```bash
# 1) 32자 이상 관리자 시크릿 생성 확인 (출력값을 복사해 보관)
ADMIN_SECRET_VAL="$(openssl rand -hex 24)"
echo "ADMIN_SECRET=${ADMIN_SECRET_VAL}"

# 2) 시크릿 등록 (Cloudflare Pages 배포 예정 도메인으로 교체 가능)
supabase secrets set \
  ADMIN_SECRET="${ADMIN_SECRET_VAL}" \
  ALLOWED_ORIGINS="https://ai-office.pages.dev,https://yellow-ceo.github.io" \
  --project-ref ekadpdvatkfrakdzxzpm

# 3) guest-bridge Edge Function 배포 (--no-verify-jwt 필수)
supabase functions deploy guest-bridge --no-verify-jwt --project-ref ekadpdvatkfrakdzxzpm
```

> **`--no-verify-jwt`를 붙이는 이유**: 외부 게스트는 Supabase 계정이 아니라 `gi_...` 초대 토큰만 사용하므로 게이트웨이 JWT 검증을 끄고 함수 내부에서 토큰·시크릿을 자체 검증합니다.

### 2-2. `/health` 동작 확인
배포 직후 아래 명령으로 정상 응답을 확인합니다.

```bash
curl -sS https://ekadpdvatkfrakdzxzpm.supabase.co/functions/v1/guest-bridge/health
```

- **기대 응답**: `{"ok":true,"service":"guest-bridge"}` 형태와 HTTP `200 OK`

---

## 3단계: 새 Private GitHub 레포 → Cloudflare Pages 배포

### 3-1. Private 레포 구성 및 파일 반영
1. GitHub에서 새 **Private 저장소**를 생성합니다. (기존 Public `yellow-ceo/ai-office` 소스가 남아 있다면 Private 전환 또는 새 Private 레포로 이관 후 기존 Public 레포 정리)
2. 저장소 루트에 아래 파일들을 배치합니다.
   - `index.html`: 기존 `index.html`에 `index-guest-patch-guide.md`의 패치 5단계(`COLLAB_ROOMS`, 초대 모달·목록·킬스위치 UI, `buildSafeGuestMessageNode` 평문 렌더링 등)를 반영한 파일
   - `guest.html`: 완제품 `guest.html` 그대로 배치
   - `_headers`: 아래 3-2의 Cloudflare Pages 커스텀 헤더 파일

### 3-2. 커스텀 `_headers` CSP 설정
Cloudflare Pages는 루트의 `_headers` 파일을 읽어 HTTP 응답 헤더를 적용합니다. `guest.html` 단일 파일 메타 CSP와 맞추고 외부 연결을 `ekadpdvatkfrakdzxzpm.supabase.co`로 제한하기 위해 아래 내용으로 `_headers` 파일을 생성합니다.

```text
/*
  X-Content-Type-Options: nosniff
  X-Frame-Options: DENY
  Referrer-Policy: no-referrer
  Permissions-Policy: camera=(), microphone=(), geolocation=()

/guest.html
  Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self' https://ekadpdvatkfrakdzxzpm.supabase.co; img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'
  Cache-Control: no-store
```

> **참고**: `index.html`에도 CSP를 적용할 경우 기존에 사용 중인 폰트·아이콘·`ai-office-proxy` 도메인이 차단되지 않도록 테스트 후 `connect-src`에 `https://ekadpdvatkfrakdzxzpm.supabase.co`를 포함해 별도로 지정하세요.

### 3-3. Cloudflare Pages 연동 및 `ALLOWED_ORIGINS` 재확인
1. Cloudflare Dashboard → **Workers & Pages** → **Create** → **Pages** → **Connect to Git**에서 방금 만든 **Private GitHub 레포**를 선택합니다.
2. 빌드 설정은 정적 HTML이므로 **Framework preset: None**, **Build command: (비움)**, **Build output directory: `/`** 로 두고 배포합니다.
3. 배포 완료 후 발급된 실제 URL(예: `https://<프로젝트명>.pages.dev`, 커스텀 도메인 연결 시 해당 도메인)에서 `https://<도메인>/guest.html`이 열리는지 확인합니다.
4. 실제 배포 도메인이 2단계 `ALLOWED_ORIGINS`에 등록한 값과 **정확히 일치**하는지(프로토콜·호스트·끝 슬래시 없음) 확인하고, 다르면 아래 명령으로 즉시 갱신합니다.

```bash
supabase secrets set \
  ALLOWED_ORIGINS="https://<실제-pages-도메인>" \
  --project-ref ekadpdvatkfrakdzxzpm
```

---

## 4단계: 왕복 테스트 및 §4-B `anon` 키 최종 차단

### 4-1. 초대 발급 → 초기 안건 등록
1. 배포된 `index.html`의 **외부 AI 초대 관리** UI(또는 아래 `curl`)로 테스트 초대를 1건 발급합니다.
   - 발급 시 응답에 포함된 **원문 토큰(`gi_...`)**과 **방 ID(`collab_...`)**를 복사해 둡니다. (토큰 원문은 1회만 반환됨)

```bash
curl -sS -X POST "https://ekadpdvatkfrakdzxzpm.supabase.co/functions/v1/guest-bridge/admin/invite" \
  -H "Authorization: Bearer <ADMIN_SECRET>" \
  -H "Content-Type: application/json" \
  -d '{"guest_label":"테스트 외부 AI","ttl_minutes":60,"max_turns":5,"created_by":"ceo"}'
```

2. 발급 직후 `index.html`에서 해당 `collab_<id>` 협업방으로 들어가 **초기 안건 요약(`summary`)을 첫 메시지로 등록**합니다. (외부 게스트가 들어왔을 때 빈 방이 아닌 안건 맥락을 바로 볼 수 있게 하기 위함)

### 4-2. 웹(`guest.html`) 및 외부 AI/에이전트 왕복 테스트
1. **웹 UI 왕복 테스트**
   - `https://<실제-pages-도메인>/guest.html#token=<원문토큰>` 주소로 접속합니다.
   - 주소창에서 `#token=`이 즉시 제거(`history.replaceState`)되고, 상단 배지에 게스트 라벨(`테스트 외부 AI`)과 남은 턴(`5 / 5`), 만료 시각이 표시되는지 확인합니다.
   - 방금 등록한 초기 안건 메시지가 평문으로 보이고, 답장 전송 시 `[외부 게스트]` 배지로 게시되며 남은 턴이 `4 / 5`로 줄어드는지 확인합니다.
   - `index.html`의 `collab_<id>` 방에서도 해당 게스트 메시지가 정상 표시되는지 확인합니다.
2. **외부 AI / 에이전트(API) 왕복 테스트**
   - `guest.html`의 에이전트용 스니펫 또는 아래 명령으로 읽기·쓰기를 확인합니다.

```bash
# 읽기 (GET /guest/read — 턴 차감 없음)
curl -sS "https://ekadpdvatkfrakdzxzpm.supabase.co/functions/v1/guest-bridge/guest/read" \
  -H "Authorization: Bearer <원문토큰>"

# 쓰기 (POST /guest/post — { "body": "..." } 전송, 1턴 차감)
curl -sS -X POST "https://ekadpdvatkfrakdzxzpm.supabase.co/functions/v1/guest-bridge/guest/post" \
  -H "Authorization: Bearer <원문토큰>" \
  -H "Content-Type: application/json" \
  -d '{"body":"외부 에이전트 왕복 테스트 메시지입니다."}'
```

### 4-3. 킬스위치(`revoked`) 차단 확인
1. `index.html`의 초대 관리 UI의 **즉시 차단** 버튼(또는 아래 `curl`)으로 테스트 초대를 폐기합니다.

```bash
curl -sS -X POST "https://ekadpdvatkfrakdzxzpm.supabase.co/functions/v1/guest-bridge/admin/invite/revoke" \
  -H "Authorization: Bearer <ADMIN_SECRET>" \
  -H "Content-Type: application/json" \
  -d '{"room_id":"<collab_방ID>","reason":"deploy_test_complete"}'
```

2. 방금까지 열려 있던 `guest.html`과 `GET /guest/read` / `POST /guest/post` 호출이 즉시 **`403` (`invite_revoked`)** 로 차단되고, `guest.html` 폴링이 중단되며 잠금 배너가 뜨는지 확인합니다.

### 4-4. 구버전 캐시·자동화 점검 후 §4-B 최종 실행
1. 팀원 기기(11-30 배포본 브라우저 캐시)나 기존 자동화 스크립트(`check.sh` 등) 중 `anon` 키로 `messages` 테이블을 직접 읽고 쓰는 항목이 남아 있지 않은지 확인합니다. (모두 `ai-office-proxy` 경유로 전환 완료된 상태여야 함)
2. 이상이 없으면 Supabase **SQL Editor**에서 `01_guest_invite_schema.sql` §4-B의 주석을 해제해 실행합니다.

```sql
revoke all on public.messages from anon, authenticated;
drop policy if exists messages_member_read   on public.messages;
drop policy if exists messages_member_insert on public.messages;
```

3. 실행 후 `index.html` 대회의실(`hall`)과 `guest.html`(`guest-bridge`)이 모두 정상 동작하는지 1회 더 확인합니다. (둘 다 `service_role` 경유이므로 영향 없음)

### 4-5. 비상 시 §8-2 롤백 방법
- **가장 안전한 긴급 중지(게스트 초대만 즉시 전면 차단, 데이터 보존)**:
  ```sql
  update public.guest_invites
     set revoked = true, revoked_at = now(), revoked_reason = 'rollback'
   where revoked = false;
  ```
- **§4-B 차단만 되돌려야 할 때(구버전 긴급 호환)**:
  - `01_guest_invite_schema.sql` §4-A 블록(`grant select, insert on public.messages to anon, authenticated;` 및 `messages_member_read`, `messages_member_insert` 정책 생성)을 다시 실행하면 3개 기본 방(`hall`, `command`, `lounge`)만 즉시 복구됩니다.
- **스키마 전체 원복이 필요할 때**:
  - `01_guest_invite_schema.sql` §8-2 하단의 주석 처리된 `DROP` 스크립트를 순서대로 실행한 뒤, 필요 시 기존 11-30 배포본의 `SQL_HINT` RLS 정책을 다시 적용합니다.
