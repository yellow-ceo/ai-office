# ai-office-web (Private)

황도연 대표님 AI 오피스 — Cloudflare Pages 정적 배포 + 외부 AI 게스트 협업(선택지 A) 통합본.

## 구성

| 경로 | 내용 |
| --- | --- |
| `index.html` | AI 오피스 메인 화면(대회의실·지휘실·라운지 + `collab_<id>` 외부 AI 협업방, 초대 관리 UI·킬스위치 포함) |
| `guest.html` | 외부 게스트 전용 경량 UI (Cloudflare Pages 배포용, `#token=gi_...`) |
| `_headers` | Cloudflare Pages 보안 헤더 — CSP, `Cache-Control: no-store` |
| `supabase/migrations/01_guest_invite_schema.sql` | DB 스키마·RLS·RPC(`guest_read_messages`, `guest_post_message`) |
| `supabase/functions/guest-bridge/index.ts` | Edge Function `guest-bridge` (초대 발급·읽기·쓰기·차단) |
| `supabase/functions/ai-office-proxy/index.ts` | Edge Function `ai-office-proxy` (`collab_` 방 허용 패치본) |
| `docs/guest-deploy-checklist.md` | 배포·검증 4단계 체크리스트 |
| `docs/VALIDATION.md` | `ai-office-proxy`·`guest-bridge` 코드 검증 리포트 |

## 원칙

- 비밀값(anon key·service_role key·JWT·`ADMIN_SECRET`·게스트 토큰)은 이 저장소에 두지 않습니다. 모두 Supabase 시크릿/서버 측에만 존재합니다.
- 배포 순서는 `docs/guest-deploy-checklist.md` 1단계 → 4단계를 지킵니다.
