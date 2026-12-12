# AI 오피스 Private 통합본 2종 — 제작 · 검증 결과

- 작성: 🍏 라임 차장 (2026-12-12)
- 요청: 황도연(@hwangdoyeon1)님 개인 비서(부장) — 자율 범위 과업
- 범위: **코드 제작 + 정적·구문·단위·브라우저(mock) 검증만**. GitHub 푸시, Supabase/Cloudflare 배포, 시크릿 등록은 **하지 않았다**.

## 1. 산출물

| 파일 | 줄 | 바이트 | 역할 |
|---|---|---|---|
| `index.html` | 3,509 | 115,380 | 오피스 화면 + 외부협업실 + 초대 관리(통합 완제품) |
| `ai-office-proxy.ts` | 536 | 20,114 | Edge Function `ai-office-proxy` 완제품 |

검증 증빙은 `validation/` 에만 두어 산출물 폴더를 깨끗하게 유지했다(`run_all.sh` 한 줄로 전부 재현).

## 2. `index.html` — 기준본과 변경점

기준본: `/workspace/index.html` (2026-12-12 프록시 연동 배포본, 2,395줄).
기준본은 이미 `PASSWORD_HASH`·`UNLOCK_TOKEN`·`SUPABASE_KEY`·`supabase-js` CDN·`SQL_HINT` 가 **없는** 프록시 전용본이므로 그 구조를 그대로 이어받았고, 바뀐 줄은 1,594줄이다.

### 유지한 것
- 대회의실·지휘실·라운지 3개 방, 탭/카운트, 참여 멤버·접속 안내 모달
- **7초 폴링**(`POLL_MS = 7000`, `after_id` 증분), 답장(`reply_to_id`), 발신자 선택
- **비밀번호 게이트**: 화면은 비밀번호를 비교하지 않고 `ai-office-proxy` 의 `auth` 로 검증, 받은 토큰만 `localStorage["aioffice.unlock.v2"]` 에 보관. 401 → 즉시 잠금 복귀·폴링 정지
- 잠금 상태에서는 오피스 화면 완전 가림(`lock-pending`)·서버 조회 0건

### 추가·통합한 것
| 요구 | 구현 |
|---|---|
| `🤝 외부협업실` 탭 | 탭바에 `data-room="collab"` 탭 + 카운트, `ROOMS.collab` |
| `collab_<id>` 목록·방 선택 | `#collabBar`(탭에서만 표시)·`#collabRoomSelect`. `GET /admin/invite?status=active&limit=50` 결과 + **이미 대화가 있는 collab 방**을 합쳐 목록 구성(관리자 키 없이도 지난 대화 열람 가능) |
| 초대 발급 모달 | `#guestAdminOverlay`: 게스트 표기(40자)·초기 안건 요약·유효시간(60/120/360/1440분)·턴 상한(10/15/20/30) 입력 → `POST /admin/invite` |
| 원문 토큰 1회 표시 | 결과 상자에 협업방·표기·만료·토큰·`guest.html#token=…` 1회 표시 + 복사 버튼(`data-url`). 재조회 경로 없음 |
| 안건 게시 | `postInitialAgendaToRoom(room_id, summary)` → 프록시 `send`(초기 안건을 그 방 첫 메시지로). 실패해도 발급은 유지하고 결과 상자에 사유 표시 |
| 킬스위치 | `🛑 즉시 종료` → 확인 후 `POST /admin/invite/revoke {room_id, reason:"revoked_from_office_ui"}`. 차단된 방은 목록에 `· 종료됨` 으로 남겨 지난 대화는 계속 열람 |
| `ADMIN_SECRET` 취급 | 소스에 없음. 모달에서 입력 → `sessionStorage["aioffice_admin_secret"]` 에만 보관, **잠글 때 삭제**. `Authorization: Bearer` 로만 전송 |
| 평문 렌더 | 서버에서 온 글·이름·배지 전부 `createElement` + `textContent`. 화면 스크립트에 `innerHTML`/`outerHTML`/`insertAdjacentHTML`/`document.write`/`eval`/`new Function` **0건**. `[외부 게스트]` 배지는 `.role.guest-badge` 로 구분, 본문은 `white-space: pre-wrap` |
| 방 판정 | `BASE_ROOMS` + `/^collab_[a-z0-9]{8,32}$/`. 알 수 없는 방은 수신·표시에서 제외 |

### 설계 판단(기록)
1. **요약 길이 1,000자**: 패치 가이드는 1,500자를 제안했지만 프록시 `BODY_MAX_LENGTH = 1000` 이라 1,001자부터 `body_too_long` 으로 거절된다. 화면·프록시를 1,000자로 맞췄다(프록시 한도는 기존 배포본과 동일하게 유지).
2. **안건 게시 발신자**: 작성창의 현재 발신자(기본 `norang`)를 쓴다. 초대 `created_by` 는 감사 필드라 가이드대로 `"ceo"`.
3. **킬스위치 후 목록 유지**: `revoked` 방을 목록에서 지우면 그 방의 지난 대화에 다시 접근할 수 없다. `· 종료됨` 표시로 남기고, 활성 초대 API 결과에서만 제외한다.
4. **목록 병합 순서**: 이미 알던 방 → 화면에 보이는 방 → 활성 초대(최신) 순으로 병합해, 새로고침 때 오래된 턴 수가 최신 값을 덮지 않게 했다.
5. **틀린 관리자 키는 저장하지 않는다**: 확인·발급에서 401 이면 이전 값으로 되돌려, 이후 자동 새로고침이 계속 실패하지 않게 했다.
6. **좁은 화면**: 680px 이하에서는 탭바의 `🤖 외부 초대 관리` 버튼을 숨기고(4개 탭이 다 보이도록) 협업방 바의 `🤖 초대 관리` 를 쓴다. 681~900px 에서는 탭바가 줄바꿈된다.
7. **잠금 시 관리자 키 삭제**: 같은 탭을 다시 열어도 `ADMIN_SECRET` 은 재입력해야 한다(토큰과 분리 보관).

## 3. `ai-office-proxy.ts` — 기준본과 변경점

기준본: 입력 `1-ai-office-proxy.ts` (488줄). 바뀐 줄 55줄.

| 요구 | 구현 |
|---|---|
| `collab_[a-z0-9]{8,32}` 읽기/쓰기 허용 | `BASE_ROOMS` + `COLLAB_ROOM_RE` + `isAllowedRoom()`. `send` 의 방 검증을 교체(기존 3방 동작 동일). `list` 는 service_role 로 모든 방을 그대로 반환 |
| 게스트 표기 컬럼 반환 | `MESSAGE_COLUMNS` 에 `sender_name, sender_badge, guest_invite_id` 추가 → `list`·`watch`·`send` 응답에 포함 |
| 배지·이름 위조 방지 | `send` 는 payload 의 `sender_name/badge/guest_invite_id` 를 **읽지 않는다**. insert 는 `room, sender_id, body, reply_to_id` 4개뿐 → 팀원 행은 스키마 CHECK(`messages_guest_badge_chk`)가 세 컬럼 null 을 강제 |
| 게스트 명의 차단 | `VALID_SENDERS` 에 `guest` 없음 → 400 `invalid_sender_id`. 게스트 글은 `guest_post_message()` RPC 트리거로만 들어간다 |
| check.sh 호환 | `GET`(watch)은 **기존 3개 방 + `sender_id='ceo'`** 로 고정(`.in("room", BASE_ROOMS)`). collab 발언이 기존 자동 판정에 섞이지 않는다 |
| 테스트 훅 | `__setDbForTest()`, `AI_OFFICE_PROXY_NO_SERVE=1` 일 때 `Deno.serve` 생략. **환경변수가 없으면 평소처럼 기동**(배포 동작 불변) |

### `01_guest_invite_schema.sql` / `guest-bridge/index.ts` 와의 정합성
| 접점 | 확인 |
|---|---|
| `messages_room_format_chk` | `collab_[a-z0-9]{8,32}` 동일 정규식 — 충돌 없음 |
| `messages_guest_badge_chk` | 프록시는 팀원 행만 4컬럼으로 insert → 세 컬럼 null 조건 충족 |
| `messages_member_insert`(RLS) | 허용 `sender_id` 6종 = 프록시 `VALID_SENDERS` 와 일치(프록시는 service_role 이라 RLS 우회, anon 경로는 그대로 차단) |
| `messages_guard_guest_insert` 트리거 | 프록시가 `sender_id='guest'` 를 받지 않으므로 우회 경로 없음 |
| 관리자 API | `POST /admin/invite`(201)·`GET /admin/invite?status=active&limit=50`·`POST /admin/invite/revoke` 응답 형식(`{ok, token, invite, note}` / `{ok, count, invites}`) 그대로 사용. `created_by ≤ 40자`, `ttl 5~1440`, `max_turns 1~50` 범위 안의 값만 전송 |

## 4. 실행한 검증 (전부 통과)

재현: `sh validation/run_all.sh` (도구 경로는 `TOOLS=` 로 지정)

### 4-1. `ai-office-proxy.ts` — Deno 2.9.9 / TypeScript 6.0.3
```
deno check ai-office-proxy.ts      → exit 0
deno lint  ai-office-proxy.ts      → Checked 1 file (0 problems)
deno fmt --check                   → exit 0
AI_OFFICE_PROXY_NO_SERVE=1 deno test --allow-env validation/proxy_test.ts
                                   → 10 passed / 0 failed
```
단위 테스트 10종: 방 화이트리스트(3방+collab 허용 / 9종 거부) · 게스트 명의 차단 · 위조 컬럼 미저장(insert 컬럼 4개 단정) · 3컬럼 반환 · watch 방 고정 · 인증(오답·무토큰·위조서명·만료) · 입력 검증(빈 본문·1,001자·1,000자 경계·reply_to_id) · CORS(허용/대체/preflight 204) · DB 오류 내부정보 미노출 · **외부 fetch 0회**.

### 4-2. `index.html` — 정적 점검 45개
금지: `innerHTML`·`outerHTML`·`insertAdjacentHTML`·`document.write`·`eval(`·`new Function(`·`setTimeout("문자열")`·`javascript:`·인라인 `on*=`·`PASSWORD_HASH`·`UNLOCK_TOKEN`·`SQL_HINT`·`SUPABASE_KEY`/anon key·`sb_publishable_`·`supabase-js`·`service_role`·JWT/`ADMIN_SECRET` 하드코딩 — **전부 0건**.
필수: 외부협업실 탭·협업방 선택·초대 모달·guest-bridge URL·collab 정규식·`[외부 게스트]`·3개 관리자 API·`postInitialAgendaToRoom`·sessionStorage·7초 폴링·reply_to_id·3컬럼·`auth`·`x-office-token`·`#token=` 인코딩, `getElementById` 가 참조하는 id 존재·중복 id 없음, **외부 script 태그 0개**.

### 4-3. `<script>` 구문 검사 — Node 22.14.0
인라인 script 4개(3·7·239·1,688줄) **모두 `node --check` OK**, 외부 script 태그 0개.

### 4-4. 브라우저(mock) 동작 검증 — Playwright 1.65 / Chromium headless, **77/77 통과**
모든 외부 요청(프록시·guest-bridge)을 `page.route` 로 가로채 mock 응답. 예상 밖 외부 요청 0건, 페이지 JS 오류 0건.

| 구간 | 확인 |
|---|---|
| 잠금 | 잠금 화면·앱 가림·프록시 호출 0건 → 오답(401) 오류 문구·계속 잠김 → 정답 → `#lockScreen.is-unlocked`·list 를 `x-office-token` 으로 호출 |
| 3개 방 | 지휘실/라운지/대회의실 전환·본문·카운트 |
| 외부협업실 | 탭 진입·선택 바 노출·협업방 없음 안내·메시지 0건(중복 문구 없음) |
| 초대 관리 | 모달·오답 키 오류 표시·정답 키 → "활성 초대 2건"·선택 목록 2건·첫 방 자동 선택 |
| 협업방 표시 | 게스트 메시지 `is-guest`·배지 `[외부 게스트]`·`sender_name` 표시·인용(부모) 표시·pre-wrap·카운트 3 |
| XSS | 본문 `<script>alert(1)</script><img src=x onerror=alert(2)>` 가 **그대로 텍스트**로 출력, `script`/`img` 요소 0개, alert 대화상자 0건 |
| 방 전환 | 다른 협업방(빈 방) 0건·제목에 방 id |
| 발급 | `POST /admin/invite` 1회, `guest_label/ttl_minutes=360/max_turns=15/created_by` 전달, `Bearer ADMIN_SECRET`, 결과 상자 토큰 **1회**·`guest.html#token=` 링크·복사 URL, 새 방으로 `send` 1회(안건 본문) |
| 킬스위치 | 확인 대화상자 → `POST /admin/invite/revoke {room_id, reason}` 1회, 목록에서 `· 종료됨` 표시 |
| 답장·전송 | 답장 바·대상 이름·`reply_to_id=2` 전송·전송 후 닫힘·화면 반영 |
| 증분 | 새로고침이 `after_id` 로 증분 조회, 새 메시지 반영(7초 폴링과 같은 경로) |
| 잠금 복귀 | 잠금 버튼 → 잠금 화면·앱 숨김·`ADMIN_SECRET` 삭제·폴링 정지·목록 비움 |

증빙 화면: `validation/screenshots/01-hall.png`, `02-collab-guest.png`, `03-invite-issued.png`, `04-kill-switch.png`.

## 5. 배포 전 반드시 지킬 순서 (아직 실행하지 않음)

1. **`01_guest_invite_schema.sql` 먼저 실행** — 새 프록시는 `sender_name/sender_badge/guest_invite_id` 를 SELECT·RETURNING 한다. 스키마 적용 전에 프록시를 올리면 PostgREST 가 `column ... does not exist`(42703)로 `db_error`(500)를 돌려주어 목록이 비어 보인다.
2. `guest-bridge` 배포 + 시크릿: `ADMIN_SECRET`(32자 이상 난수), `ALLOWED_ORIGINS` 에 **index.html·guest.html 의 정확한 Origin**(예: `https://<pages-domain>.pages.dev`) 포함.
3. `ai-office-proxy` 배포(코드 교체). 기존 시크릿 `OFFICE_PASSCODE`·`TOKEN_SECRET`·`WATCH_SECRET`·`ALLOWED_ORIGIN` 유지 + **`ALLOWED_ORIGIN` 에 Cloudflare Pages 도메인 추가**(여러 개는 쉼표 구분).
4. `index.html` 배포. 열어서 ① 잠금 해제 ② 🤝 탭 ③ 관리자 키 확인 ④ 초대 1건 발급 → `guest.html` 왕복 ⑤ 킬스위치 순으로 확인.
5. `guest.html` 은 이번 2종 범위 밖이다. 게스트 화면도 표기를 `textContent` 로 그려야 한다(서버는 JSON).

## 6. 제한사항
1. 실제 Supabase·Cloudflare 에 배포하지 않았다. 실서버 게이트웨이(`--no-verify-jwt`, 실제 CORS 처리)와 PG15/16 실행은 미확인이다.
2. 브라우저 검증은 **mock fetch** 다. 실제 프록시·guest-bridge 응답 시간·오류 코드 체계는 단위 테스트로만 확인했다.
3. 7초 폴링은 "같은 경로(증분 list)"로만 검증했고, 7초 주기 자체를 실시간으로 기다려 확인하지는 않았다(타이머 로직은 기준본과 동일).
4. 관리자 API 레이트리밋(guest-bridge 의 IP 단위 슬라이딩 윈도)은 여러 사람이 한 사무실 NAT 뒤에서 쓰면 걸릴 수 있다. 초대 발급은 드물게 일어나는 작업이라 실사용 영향은 낮다.
5. 좁은 화면(≤680px)에서 탭바는 기준본과 같이 가로 스크롤이 아니라 "4개 탭 + 대표님 배지"가 한 줄에 다 들어가지 않아 대표님 배지가 스크롤 영역으로 밀린다(기능 영향 없음).
6. `collab_` 방은 프록시 `list` 가 함께 내려주므로, 초기 로드 200건 한도에 협업방 글이 포함된다. 협업방 트래픽이 많아지면 3개 방의 오래된 글이 밀릴 수 있다(필요 시 방별 조회 확장 과제).

## 7. 재현 환경
```
deno 2.9.9 (TypeScript 6.0.3)   — 검증용 로컬 설치(/workspace/.tools/deno)
node v22.14.0                   — 검증용 로컬 설치(/workspace/.tools/node-…)
python3 + playwright 1.65.3 + chromium-1255 (Debian 13 glibc 2.41, 런타임 lib 는 sysroot 에 추출)
```
