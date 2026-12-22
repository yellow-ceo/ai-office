// ============================================================================
// AI 오피스 · 11명 통합 대회의실 — 외부(뮤즈팀) 초대 브리지 (3/3)
//   guest-bridge.ts  — Supabase Edge Function
//   대상 프로젝트: ekadpdvatkfrakdzxzpm
//   작성: 라임 차장 (2026-12-13) / 요청: 부장 피클 · 확정: 대표님
//
// [역할]
//   뮤즈팀 5명(muse_norang ~ muse_orange)은 각자 발급받은 초대 토큰으로
//   hall(11인 대회의실)·command(지휘실)·lounge(라운지) 3개 방에 참여한다.
//   이 함수가 그 유일한 통로다. (2026-12-13 지휘실·라운지 공용 개방)
//   · 요청 바디의 sender_id 를 신뢰하지 않는다. 초대 레코드의 member_id /
//     guest_label 로만 게시한다(DB guest_post_message() 가 최종 강제).
//   · room 은 hall|command|lounge 중 하나만 허용하고, 없으면 기본 'hall' 이다.
//     그 밖의 값은 400 invalid_room 으로 거부한다(이전에는 hall 외 값이 403).
//   · 초대는 계속 hall 을 기본 방으로 발급되지만, 어떤 초대든 3개 방 모두
//     읽기·쓰기할 수 있다(DB 가 방 값을 초대 room_id 로 제한하지 않는다).
//   · DB 접근은 01_reset_11member_schema.sql + 02_open_all_rooms_to_muse.sql 의 RPC 로만 한다.
//       guest_read_messages / guest_post_message
//       guest_issue_invite / guest_list_invites / guest_revoke_invite
//
// [배포]
//   supabase functions deploy guest-bridge --no-verify-jwt --project-ref ekadpdvatkfrakdzxzpm
//   supabase secrets set ADMIN_SECRET='<32자 이상 난수>' \
//                         ALLOWED_ORIGINS='https://yellow-ceo.github.io'
//   * SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY 는 런타임이 자동 주입한다.
//   * ADMIN_SECRET 이 비어 있으면 OFFICE_PASSCODE(16자 이상)를 관리자 키로 쓴다.
//     둘 다 없으면 관리자 기능은 503 admin_disabled 로 닫힌다(fail-closed).
//   * ALLOWED_ORIGINS 가 비어 있으면 기본 https://yellow-ceo.github.io 만 허용한다.
//     서버→서버(에이전트) 호출은 CORS 와 무관하게 동작한다.
//   * --no-verify-jwt 인 이유: 게스트는 Supabase 사용자가 아니라 초대 토큰만 가진다.
//     게이트웨이 JWT 대신 이 함수가 모든 요청을 자체 검증한다.
//
// [엔드포인트]
//   GET    /guest/read?room=hall|command|lounge&after_id=&limit=
//                                                  게스트: 해당 방(기본 hall) 메시지 읽기
//   POST   /guest/post?room=hall|command|lounge { body }
//          (쿼리 대신 바디 { room, body } 도 가능 — 쿼리가 우선)
//                                                  게스트: 해당 방(기본 hall)에 1턴 게시
//   POST   /admin/invite { member_id, guest_label,
//                          ttl_minutes?, max_turns?, created_by? }
//                                                  관리자: 초대 발급(토큰 1회 반환, 기본 방 hall)
//   GET    /admin/invite?status=&limit=            관리자: 초대 목록/상태
//          (GET /admin/invites 도 같은 응답)
//   POST   /admin/invite/revoke { invite_id | member_id, reason? }
//   POST   /admin/revoke, DELETE /admin/invite?id= 관리자: 즉시 차단(별칭)
//   GET    /health                                 상태 확인
//
// [보안 원칙]
//   · 토큰 원문은 DB 에 없다(SHA-256 only). 응답·로그에도 남기지 않는다.
//   · 관리자 키는 SHA-256 다이제스트 상수시간 비교(길이 누출 없음).
//   · 오류 응답은 코드 + 고정 문구만. 내부 예외/스택/SQL 은 노출하지 않는다.
//   · CORS 는 ALLOWED_ORIGINS 정확 일치 + Vary: Origin.
//   · 본문은 Unicode 코드 포인트 기준 2,000자(DB char_length 와 동일 척도),
//     제어문자·시크릿(API 키·비밀번호)·개인정보(주민번호·휴대전화·카드) 차단.
// ============================================================================

import { createClient } from "npm:@supabase/supabase-js@2";

// ────────────────────────────────────────────────────────────── 환경 설정 ──
const BODY_MAX_CHARS = 2000; // 코드 포인트 기준(SQL char_length 와 동일)
const MAX_REQUEST_BYTES = 16 * 1024;
const MAX_LABEL_CHARS = 40;

const DEFAULT_TTL_MINUTES = 10080; // 7일
const MIN_TTL_MINUTES = 1;
const MAX_TTL_MINUTES = 43200; // 30일
const DEFAULT_MAX_TURNS = 100;
const MIN_TURNS = 1;
const MAX_TURNS_CAP = 1000;

const TOKEN_RE = /^gi_[A-Za-z0-9_-]{43}$/; // "gi_" + base64url(32B)
const ROOM_DEFAULT = "hall"; // room 미지정 시 기본 방(기존 계약과 동일)
const ROOMS: ReadonlySet<string> = new Set(["hall", "command", "lounge"]);
const GUEST_BADGE = "[✨ 뮤즈팀]"; // SQL muse_badge() 와 같은 문자열(테스트로 고정)
const BIRD_BADGE = "[🐦 버드]"; // SQL guest_badge('bird_norang') 와 같은 문자열
function guestBadge(memberId: string): string {
  return memberId === "bird_norang" ? BIRD_BADGE : GUEST_BADGE;
}
const MUSE_MEMBERS: ReadonlySet<string> = new Set([
  "muse_norang",
  "muse_lime",
  "muse_yuza",
  "muse_gamgyul",
  "muse_orange",
  "bird_norang",
]);

function env(name: string): string {
  try {
    return (Deno.env.get(name) ?? "").trim();
  } catch {
    return "";
  }
}

function allowedOrigins(): string[] {
  const raw = env("ALLOWED_ORIGINS");
  if (!raw) return ["https://yellow-ceo.github.io"];
  const list = raw
    .split(",")
    .map((s) => s.trim())
    .filter((s) => /^https?:\/\/[a-z0-9.:-]+$/i.test(s));
  return list.length > 0 ? list : ["https://yellow-ceo.github.io"];
}

// ────────────────────────────────────────────────────────────────── 타입 ──
type RpcError = { message?: string; code?: string } | null;
type RpcResult = { data: unknown; error: RpcError };

interface Db {
  rpc(fn: string, args?: Record<string, unknown>): PromiseLike<RpcResult>;
}

type Route =
  | "guest_read"
  | "guest_post"
  | "admin_create"
  | "admin_list"
  | "admin_revoke"
  | "health"
  | "not_found"
  | "method_not_allowed";

/** DB RPC 상태 코드 → HTTP 상태 */
const ERROR_STATUS: Record<string, number> = {
  invalid_token: 401,
  invite_revoked: 403,
  invite_expired: 403,
  room_forbidden: 403,
  sender_mismatch: 403,
  turn_limit: 429,
  rate_limited: 429,
  empty_body: 400,
  too_long: 413,
  invalid_chars: 400,
  blocked_secret: 422,
  blocked_pii: 422,
  invalid_member_id: 400,
  invalid_guest_label: 400,
  invalid_room: 400,
  invalid_selector: 400,
  invalid_status: 400,
  invalid_token_hash: 400,
  token_collision: 500,
  ambiguous_selector: 409,
  not_found: 404,
  payload_invalid: 400,
  unauthorized: 401,
  admin_disabled: 503,
  not_found_route: 404,
  method_not_allowed: 405,
  internal_error: 500,
};

/** 외부에 내보내는 고정 문구(내부 사정을 담지 않는다) */
const ERROR_MESSAGE: Record<string, string> = {
  invalid_token:
    "초대 토큰이 유효하지 않습니다. 발급받은 링크를 다시 확인해 주세요.",
  invite_revoked:
    "이 초대는 종료되었습니다. 담당자에게 새 초대를 요청해 주세요.",
  invite_expired:
    "초대 유효 시간이 지났습니다. 담당자에게 새 초대를 요청해 주세요.",
  room_forbidden: "이 초대는 해당 방에 접근할 수 없습니다.",
  sender_mismatch: "이 초대의 발신자로만 게시할 수 있습니다.",
  turn_limit: "허용된 작성 횟수를 모두 사용했습니다. 읽기는 계속 가능합니다.",
  rate_limited: "요청이 너무 잦습니다. 잠시 뒤 다시 시도해 주세요.",
  empty_body: "본문이 비어 있습니다.",
  too_long: "본문이 너무 깁니다(최대 2,000자). 길이를 줄여 주세요.",
  invalid_chars: "허용되지 않는 제어문자가 포함되어 있습니다.",
  blocked_secret:
    "API 키·비밀번호로 보이는 문자열이 있어 전송할 수 없습니다. 해당 부분을 지우고 다시 시도해 주세요.",
  blocked_pii:
    "개인정보(주민등록번호·카드번호·전화번호)로 보이는 값이 있어 전송할 수 없습니다. 해당 부분을 지우고 다시 시도해 주세요.",
  invalid_member_id: "뮤즈팀 5명 또는 버드 노랭이 중 한 명을 member_id 로 지정해 주세요.",
  invalid_guest_label: "게스트 표기는 1~40자로 입력해 주세요.",
  invalid_room: "방 이름이 올바르지 않습니다(hall·command·lounge 중 하나).",
  invalid_selector: "invite_id 또는 member_id 중 하나만 지정해 주세요.",
  invalid_status: "status 는 all·active·revoked·expired 중 하나입니다.",
  token_collision: "초대 발급에 실패했습니다. 다시 시도해 주세요.",
  ambiguous_selector:
    "같은 방에 활성 초대가 여러 건입니다. invite_id 로 지정해 주세요.",
  not_found: "해당 초대를 찾을 수 없습니다.",
  payload_invalid: "요청 형식이 올바르지 않습니다.",
  unauthorized: "인증이 필요합니다.",
  admin_disabled: "관리자 기능이 설정되지 않았습니다.",
  not_found_route: "없는 경로입니다.",
  method_not_allowed: "허용되지 않은 메서드입니다.",
  internal_error:
    "서버에서 요청을 처리하지 못했습니다. 잠시 뒤 다시 시도해 주세요.",
};

// ────────────────────────────────────────────────────────────────── 유틸 ──
const enc = new TextEncoder();

function jsonHeaders(origin: string | null): Headers {
  const h = new Headers({
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
    "x-content-type-options": "nosniff",
    vary: "Origin",
  });
  if (origin) h.set("access-control-allow-origin", origin);
  return h;
}

function corsFor(req: Request): string | null {
  const origin = req.headers.get("origin");
  if (!origin) return null;
  return allowedOrigins().includes(origin) ? origin : null;
}

function preflight(req: Request): Response {
  const origin = corsFor(req);
  const h = jsonHeaders(origin);
  h.set("access-control-allow-methods", "GET, POST, DELETE, OPTIONS");
  h.set(
    "access-control-allow-headers",
    "authorization, content-type, x-admin-secret",
  );
  h.set("access-control-max-age", "600");
  return new Response(null, { status: 204, headers: h });
}

function json(
  req: Request,
  body: unknown,
  status = 200,
  requestId = "",
  extra?: Record<string, string>,
): Response {
  const h = jsonHeaders(corsFor(req));
  if (requestId) h.set("x-request-id", requestId);
  if (extra) {
    for (const [k, v] of Object.entries(extra)) h.set(k, v);
  }
  return new Response(JSON.stringify(body), { status, headers: h });
}

function fail(
  req: Request,
  requestId: string,
  code: string,
  statusOverride?: number,
  extra?: Record<string, string>,
): Response {
  const status = statusOverride ?? ERROR_STATUS[code] ?? 400;
  return json(
    req,
    {
      ok: false,
      error: code,
      message: ERROR_MESSAGE[code] ?? "요청을 처리하지 못했습니다.",
      request_id: requestId,
    },
    status,
    requestId,
    extra,
  );
}

function hex(bytes: ArrayBuffer | Uint8Array): string {
  const b = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let s = "";
  for (const x of b) s += x.toString(16).padStart(2, "0");
  return s;
}

async function sha256Hex(input: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", enc.encode(input));
  return hex(digest);
}

/** 길이·내용에 따라 걸리는 시간이 달라지지 않는 문자열 비교 */
async function timingSafeEqual(a: string, b: string): Promise<boolean> {
  const [da, db] = await Promise.all([sha256Hex(a), sha256Hex(b)]);
  if (da.length !== db.length) return false;
  let diff = 0;
  for (let i = 0; i < da.length; i++) {
    diff |= da.charCodeAt(i) ^ db.charCodeAt(i);
  }
  return diff === 0;
}

function base64Url(bytes: Uint8Array): string {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function newInviteToken(): string {
  const bytes = new Uint8Array(32);
  crypto.getRandomValues(bytes);
  return "gi_" + base64Url(bytes);
}

function bearer(req: Request): string {
  const raw = req.headers.get("authorization") ?? "";
  const m = /^Bearer\s+(.+)$/i.exec(raw.trim());
  return m ? m[1].trim() : "";
}

/**
 * 클라이언트 IP 추정.
 * X-Forwarded-For 의 첫 값은 클라이언트가 임의로 넣을 수 있으므로 신뢰하지 않는다.
 * 플랫폼이 붙여 주는 헤더(cf-connecting-ip, x-real-ip)를 먼저 보고,
 * XFF 는 마지막(가장 가까운 프록시가 추가한) 값만 쓴다.
 */
function clientIp(req: Request): string {
  const cf = (req.headers.get("cf-connecting-ip") ?? "").trim();
  if (cf) return cf;
  const real = (req.headers.get("x-real-ip") ?? "").trim();
  if (real) return real;
  const parts = (req.headers.get("x-forwarded-for") ?? "")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  return parts.length ? parts[parts.length - 1] : "unknown";
}

/** 줄바꿈/탭/CR 만 허용. 다른 제어문자가 있으면 true */
function hasBadControls(s: string): boolean {
  // deno-lint-ignore no-control-regex
  return /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/.test(s);
}

/** 코드 포인트 길이 (= PostgreSQL char_length) */
function charLength(s: string): number {
  return Array.from(s).length;
}

/** 한 줄 텍스트 정리: 제어문자 제거, 앞뒤 공백 제거, 코드 포인트 기준 자르기 */
function cleanText(v: unknown, max: number): string {
  if (typeof v !== "string") return "";
  // deno-lint-ignore no-control-regex
  const flat = v.replace(/[\u0000-\u001F\u007F]/g, " ").trim();
  return Array.from(flat).slice(0, max).join("").trim();
}

// ───────────────────────────────────────────────────── 간이 Rate Limit ──
/**
 * 슬라이딩 윈도우. Edge Function 인스턴스 메모리에만 존재하므로 "인스턴스별" 제한이다.
 * 최종 방어선은 DB 의 min_post_interval_seconds 와 턴 상한이다.
 */
class SlidingWindow {
  private hits = new Map<string, number[]>();
  constructor(
    private readonly limit: number,
    private readonly windowMs: number,
  ) {}

  take(key: string, now = Date.now()): { ok: boolean; retryAfterMs: number } {
    const from = now - this.windowMs;
    const arr = (this.hits.get(key) ?? []).filter((t) => t > from);
    if (arr.length >= this.limit) {
      const oldest = arr[0] ?? now;
      this.hits.set(key, arr);
      return {
        ok: false,
        retryAfterMs: Math.max(0, oldest + this.windowMs - now),
      };
    }
    arr.push(now);
    this.hits.set(key, arr);
    if (this.hits.size > 5000) this.prune(now);
    return { ok: true, retryAfterMs: 0 };
  }

  private prune(now: number): void {
    const from = now - this.windowMs;
    for (const [k, v] of this.hits) {
      const kept = v.filter((t) => t > from);
      if (kept.length === 0) this.hits.delete(k);
      else this.hits.set(k, kept);
    }
  }
}

const limiterAll = new SlidingWindow(180, 60_000); // 모든 요청/IP/분
const limiterRead = new SlidingWindow(60, 60_000); // 게스트 읽기/토큰/분
const limiterPost = new SlidingWindow(30, 60_000); // 게스트 게시 시도/토큰·IP/분
const limiterAuthFail = new SlidingWindow(20, 300_000); // 인증 실패/IP/5분

// ──────────────────────────────────────────────── 민감 문자열 점검 ──
const SECRET_PATTERNS: RegExp[] = [
  /\bsk-(?:ant-)?[A-Za-z0-9_-]{16,}\b/, // OpenAI / Anthropic
  /\bgh[pousr]_[A-Za-z0-9]{20,}\b/, // GitHub
  /\bAKIA[0-9A-Z]{16}\b/, // AWS access key
  /\bxox[baprs]-[A-Za-z0-9-]{10,}\b/, // Slack
  /\bAIza[0-9A-Za-z_-]{30,}\b/, // Google API key
  /\bsb_secret_[A-Za-z0-9_-]{10,}\b/, // Supabase secret key
  /\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/, // JWT
  /-----BEGIN [A-Z ]{0,30}PRIVATE KEY-----/,
  /\b(?:api[_-]?key|secret[_-]?key|passwd|password|access[_-]?token|service[_-]?role[_-]?key)\b\s*[:=]\s*["']?[A-Za-z0-9_\-./+=]{12,}/i,
];

function luhnDigits(candidate: string): boolean {
  const digits = candidate.replace(/\D/g, "");
  if (digits.length < 15 || digits.length > 19) return false;
  let sum = 0;
  let dbl = false;
  for (let i = digits.length - 1; i >= 0; i--) {
    let d = digits.charCodeAt(i) - 48;
    if (d < 0 || d > 9) return false;
    if (dbl) {
      d *= 2;
      if (d > 9) d -= 9;
    }
    sum += d;
    dbl = !dbl;
  }
  return sum % 10 === 0;
}

function looksLikeCard(s: string): boolean {
  const m = s.match(/\b(?:\d[ -]?){15,19}\b/g);
  if (!m) return false;
  return m.some((c) => luhnDigits(c));
}

/** 비밀값이면 'secret', 개인정보면 'pii', 아니면 null */
export function scanSensitive(text: string): "secret" | "pii" | null {
  for (const re of SECRET_PATTERNS) {
    if (re.test(text)) return "secret";
  }
  if (/\b\d{6}[-.\s]?[1-8]\d{6}\b/.test(text)) return "pii"; // 주민등록번호
  if (/\b01[016789][-.\s]?\d{3,4}[-.\s]?\d{4}\b/.test(text)) return "pii"; // 휴대전화
  if (looksLikeCard(text)) return "pii";
  return null;
}

// ────────────────────────────────────────────────────────────── DB 접근 ──
let cachedDb: Db | null = null;
let testDb: Db | null = null;

/** 검증 전용 주입 지점(프로덕션 경로에서는 호출되지 않는다) */
export function __setDbForTest(db: Db | null): void {
  testDb = db;
  cachedDb = null;
}

function db(): Db {
  if (testDb) return testDb;
  if (cachedDb) return cachedDb;
  const url = env("SUPABASE_URL");
  const key = env("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) throw new Error("supabase_env_missing");
  cachedDb = createClient(url, key, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { "x-application-name": "ai-office-guest-bridge-11" } },
  }) as unknown as Db;
  return cachedDb;
}

// ───────────────────────────────────────────────────────────── 라우팅 ──
export function resolveRoute(method: string, pathname: string): Route {
  const p = pathname.replace(/\/+$/, "") || "/";

  const gi = p.lastIndexOf("/guest/");
  if (gi >= 0) {
    const tail = p.slice(gi + "/guest/".length);
    if (tail === "read") {
      return method === "GET" ? "guest_read" : "method_not_allowed";
    }
    if (tail === "post") {
      return method === "POST" ? "guest_post" : "method_not_allowed";
    }
    return "not_found";
  }

  const ai = p.lastIndexOf("/admin/");
  if (ai >= 0) {
    const tail = p.slice(ai + "/admin/".length);
    if (tail === "invite" || tail === "invites") {
      if (method === "POST" && tail === "invite") return "admin_create";
      if (method === "GET") return "admin_list";
      if (method === "DELETE" && tail === "invite") return "admin_revoke";
      return "method_not_allowed";
    }
    if (tail === "invite/revoke") {
      return method === "POST" ? "admin_revoke" : "method_not_allowed";
    }
    if (tail === "revoke") {
      return method === "POST" ? "admin_revoke" : "method_not_allowed";
    }
    return "not_found";
  }

  if (p === "/health" || p.endsWith("/health")) {
    return method === "GET" ? "health" : "method_not_allowed";
  }
  return "not_found";
}

// ──────────────────────────────────────────────────────── 공통 검증 ──
async function readJson(req: Request): Promise<Record<string, unknown> | null> {
  const len = Number(req.headers.get("content-length") ?? "0");
  if (Number.isFinite(len) && len > MAX_REQUEST_BYTES) return null;
  const text = await req.text();
  if (text.length > MAX_REQUEST_BYTES) return null;
  if (!text.trim()) return null;
  try {
    const v = JSON.parse(text);
    return v && typeof v === "object" && !Array.isArray(v)
      ? (v as Record<string, unknown>)
      : null;
  } catch {
    return null;
  }
}

function asInt(v: unknown, min: number, max: number, dflt: number): number {
  // 생략(null/undefined)·빈 값은 Number() 가 0 으로 만들어 min 으로 깎이므로,
  // 숫자 변환 전에 기본값을 돌려준다(바로 아래 clampSetting 과 같은 가드).
  if (v === null || v === undefined || v === "") return dflt;
  const n = typeof v === "number" ? v : Number(v);
  if (!Number.isFinite(n)) return dflt;
  const i = Math.floor(n);
  return i < min ? min : i > max ? max : i;
}

/** 범위를 벗어난 설정값을 상한/하한으로 조정하고, 조정 여부를 함께 돌려준다. */
function clampSetting(
  v: unknown,
  min: number,
  max: number,
  dflt: number,
): { value: number; clamped: boolean } {
  if (v === null || v === undefined || v === "") {
    return { value: dflt, clamped: false };
  }
  const n = typeof v === "number" ? v : Number(v);
  if (!Number.isFinite(n)) return { value: dflt, clamped: false };
  const floor = Math.floor(n);
  const value = Math.min(Math.max(floor, min), max);
  return { value, clamped: floor !== value };
}

type AdminState = "ok" | "disabled" | "unauthorized";

/**
 * 관리자 인증.
 *   우선순위: ADMIN_SECRET → OFFICE_PASSCODE(대체 키).
 *   16자 미만이거나 둘 다 없으면 disabled(503) — 추측 가능한 키를 허용하지 않는다.
 */
function adminSecret(): string {
  const s = env("ADMIN_SECRET");
  if (s.length >= 16) return s;
  const p = env("OFFICE_PASSCODE");
  if (p.length >= 16) return p;
  return "";
}

async function adminState(req: Request): Promise<AdminState> {
  const secret = adminSecret();
  if (!secret) return "disabled";
  const provided = bearer(req) ||
    (req.headers.get("x-admin-secret") ?? "").trim();
  if (!provided) return "unauthorized";
  return (await timingSafeEqual(provided, secret)) ? "ok" : "unauthorized";
}

// ─────────────────────────────────────────────────────── 게스트 핸들 ──
type InviteError = { ok: false; error: string };
function isInviteError(v: unknown): v is InviteError {
  return !!v && typeof v === "object" && (v as { ok?: unknown }).ok === false &&
    typeof (v as { error?: unknown }).error === "string";
}

/** 요청 URL 에 room/room_id 가 와 있으면 그 값을 돌려준다(검증 없음). */
function requestedRoom(url: URL): string | null {
  const raw = url.searchParams.get("room_id") ?? url.searchParams.get("room");
  if (raw === null || raw.trim() === "") return null;
  return raw.trim();
}

/**
 * 읽기/쓰기 대상 방을 정한다(2026-12-13 개방으로 3개 방 공용).
 *   우선순위: 쿼리(?room= / ?room_id=) → 바디(room) → 기본 'hall'
 *   허용 목록 밖이면 null — 호출부가 400 invalid_room 으로 거부한다.
 */
function resolveRoom(
  url: URL,
  payload?: Record<string, unknown>,
): string | null {
  let raw = requestedRoom(url);
  if (raw === null && payload && typeof payload.room === "string") {
    raw = payload.room.trim() === "" ? null : payload.room.trim();
  }
  if (raw === null) return ROOM_DEFAULT;
  return ROOMS.has(raw) ? raw : null;
}

export async function guestRead(
  req: Request,
  url: URL,
  requestId: string,
): Promise<Response> {
  const token = bearer(req);
  if (!token) return fail(req, requestId, "invalid_token");

  const tokenHash = TOKEN_RE.test(token) ? await sha256Hex(token) : "";
  if (!tokenHash) {
    limiterAuthFail.take(clientIp(req));
    return fail(req, requestId, "invalid_token");
  }
  const rl = limiterRead.take(tokenHash);
  if (!rl.ok) {
    return fail(req, requestId, "rate_limited", 429, {
      "retry-after": String(Math.ceil(rl.retryAfterMs / 1000)),
    });
  }

  const afterIdRaw = url.searchParams.get("after_id");
  let afterId: number | null = null;
  if (afterIdRaw !== null && afterIdRaw !== "") {
    const n = Number(afterIdRaw);
    if (!Number.isInteger(n) || n < 0) {
      return fail(req, requestId, "payload_invalid");
    }
    afterId = n;
  }
  const limit = asInt(url.searchParams.get("limit"), 1, 100, 50);

  // 방 해석: ?room=hall|command|lounge, 없으면 기본 hall. 그 외 값은 400.
  const room = resolveRoom(url);
  if (room === null) return fail(req, requestId, "invalid_room", 400);

  let outcome: RpcResult;
  try {
    outcome = await db().rpc("guest_read_messages", {
      p_token_hash: tokenHash,
      p_after_id: afterId,
      p_limit: limit,
      p_room_id: room,
    });
  } catch (err) {
    logError(requestId, "guest_read", err);
    return fail(req, requestId, "internal_error", 500);
  }
  if (outcome.error) {
    logError(requestId, "guest_read_rpc", outcome.error);
    return fail(req, requestId, "internal_error", 500);
  }

  const data = outcome.data as Record<string, unknown> | null;
  if (isInviteError(data)) {
    if (data.error === "invalid_token") limiterAuthFail.take(clientIp(req));
    return fail(req, requestId, data.error);
  }
  if (!data || data.ok !== true) {
    logError(requestId, "guest_read_shape", "unexpected_payload");
    return fail(req, requestId, "internal_error", 500);
  }

  const invite = (data.invite ?? {}) as Record<string, unknown>;
  const roomId = String(invite.room_id ?? "");
  const max = Number(invite.max_turns ?? 0);
  const used = Number(invite.used_turns ?? 0);
  const remaining = Number(invite.remaining_turns ?? Math.max(0, max - used));

  return json(
    req,
    {
      ok: true,
      room: {
        id: roomId,
        member_id: String(invite.member_id ?? ""),
        guest_label: String(invite.guest_label ?? ""),
        guest_badge: guestBadge(String(invite.member_id ?? "")),
      },
      turns: {
        used,
        max,
        remaining,
        can_post: remaining > 0,
        expires_at: invite.expires_at ?? null,
      },
      messages: Array.isArray(data.messages) ? data.messages : [],
    },
    200,
    requestId,
  );
}

export async function guestPost(
  req: Request,
  url: URL,
  requestId: string,
): Promise<Response> {
  const token = bearer(req);
  if (!token) return fail(req, requestId, "invalid_token");

  const tokenHash = TOKEN_RE.test(token) ? await sha256Hex(token) : "";
  if (!tokenHash) {
    limiterAuthFail.take(clientIp(req));
    return fail(req, requestId, "invalid_token");
  }

  const ipKey = "ip:" + clientIp(req);
  const tokenKey = "t:" + tokenHash.slice(0, 16);
  const rlToken = limiterPost.take(tokenKey);
  const rlIp = limiterPost.take(ipKey);
  if (!rlToken.ok || !rlIp.ok) {
    const wait = Math.max(rlToken.retryAfterMs, rlIp.retryAfterMs);
    return fail(req, requestId, "rate_limited", 429, {
      "retry-after": String(Math.ceil(wait / 1000)),
    });
  }

  const payload = await readJson(req);
  if (!payload) return fail(req, requestId, "payload_invalid", 400);

  const raw = payload.body ?? payload.text;
  if (typeof raw !== "string") {
    return fail(req, requestId, "payload_invalid", 400);
  }

  const text = raw.trim();
  if (!text) return fail(req, requestId, "empty_body");
  if (charLength(text) > BODY_MAX_CHARS) {
    return fail(req, requestId, "too_long", 413, undefined);
  }
  if (hasBadControls(text)) return fail(req, requestId, "invalid_chars");

  const hit = scanSensitive(text);
  if (hit === "secret") return fail(req, requestId, "blocked_secret", 422);
  if (hit === "pii") return fail(req, requestId, "blocked_pii", 422);

  // 방 해석: ?room= → 바디 room → 기본 hall. 그 외 값은 400 invalid_room.
  const room = resolveRoom(url, payload);
  if (room === null) return fail(req, requestId, "invalid_room", 400);

  // 바디의 sender_id 는 참고값일 뿐이다. 초대의 member_id 와 다르면 DB 가 거부한다.
  const claimedSender = typeof payload.sender_id === "string"
    ? payload.sender_id.trim()
    : null;

  let outcome: RpcResult;
  try {
    outcome = await db().rpc("guest_post_message", {
      p_token_hash: tokenHash,
      p_body: text,
      p_room_id: room,
      p_sender_id: claimedSender,
    });
  } catch (err) {
    logError(requestId, "guest_post", err);
    return fail(req, requestId, "internal_error", 500);
  }
  if (outcome.error) {
    logError(requestId, "guest_post_rpc", outcome.error);
    return fail(req, requestId, "internal_error", 500);
  }

  const data = outcome.data as Record<string, unknown> | null;
  if (isInviteError(data)) {
    if (data.error === "invalid_token") limiterAuthFail.take(clientIp(req));
    const extra: Record<string, string> = {};
    const ms = Number((data as Record<string, unknown>).retry_after_ms ?? 0);
    if (data.error === "rate_limited" && Number.isFinite(ms) && ms > 0) {
      extra["retry-after"] = String(Math.ceil(ms / 1000));
    }
    return fail(req, requestId, data.error, undefined, extra);
  }
  if (!data || data.ok !== true) {
    logError(requestId, "guest_post_shape", "unexpected_payload");
    return fail(req, requestId, "internal_error", 500);
  }

  return json(
    req,
    {
      ok: true,
      message: data.message ?? null,
      turns: data.turns ?? null,
    },
    201,
    requestId,
  );
}

// ─────────────────────────────────────────────────────── 관리자 핸들 ──
export async function adminCreate(
  req: Request,
  _url: URL,
  requestId: string,
): Promise<Response> {
  const state = await adminState(req);
  if (state === "disabled") return fail(req, requestId, "admin_disabled", 503);
  if (state !== "ok") {
    limiterAuthFail.take(clientIp(req));
    return fail(req, requestId, "unauthorized", 401);
  }

  const payload = await readJson(req);
  if (!payload) return fail(req, requestId, "payload_invalid", 400);

  const memberId = typeof payload.member_id === "string"
    ? payload.member_id.trim()
    : "";
  if (!MUSE_MEMBERS.has(memberId)) {
    return fail(req, requestId, "invalid_member_id", 400);
  }

  const label = cleanText(
    payload.guest_label ?? payload.label,
    MAX_LABEL_CHARS,
  );
  if (!label) return fail(req, requestId, "invalid_guest_label", 400);

  const ttl = clampSetting(
    payload.ttl_minutes,
    MIN_TTL_MINUTES,
    MAX_TTL_MINUTES,
    DEFAULT_TTL_MINUTES,
  );
  const turns = clampSetting(
    payload.max_turns,
    MIN_TURNS,
    MAX_TURNS_CAP,
    DEFAULT_MAX_TURNS,
  );
  const ttlMinutes = ttl.value;
  const maxTurns = turns.value;
  const interval = asInt(payload.min_post_interval_seconds, 0, 60, 3);
  const createdBy = cleanText(payload.created_by, 40) || "admin";

  const clamped = ttl.clamped || turns.clamped;

  const client = db();

  // 토큰 해시 충돌(사실상 불가능) 시 한 번만 재시도한다.
  for (let attempt = 0; attempt < 2; attempt++) {
    const token = newInviteToken();
    const tokenHash = await sha256Hex(token);

    let outcome: RpcResult;
    try {
      outcome = await client.rpc("guest_issue_invite", {
        p_token_hash: tokenHash,
        p_member_id: memberId,
        p_guest_label: label,
        p_ttl_minutes: ttlMinutes,
        p_max_turns: maxTurns,
        p_min_post_interval_seconds: interval,
        p_created_by: createdBy,
      });
    } catch (err) {
      logError(requestId, "admin_create", err);
      return fail(req, requestId, "internal_error", 500);
    }
    if (outcome.error) {
      logError(requestId, "admin_create_rpc", outcome.error);
      return fail(req, requestId, "internal_error", 500);
    }

    const data = outcome.data as Record<string, unknown> | null;
    if (isInviteError(data)) {
      if (data.error === "token_collision" && attempt === 0) continue;
      return fail(req, requestId, data.error);
    }
    if (!data || data.ok !== true) {
      logError(requestId, "admin_create_shape", "unexpected_payload");
      return fail(req, requestId, "internal_error", 500);
    }

    return json(
      req,
      {
        ok: true,
        // 토큰 원문은 이 응답에서만 1회 노출한다. DB 에는 해시만 남는다.
        token,
        invite: data.invite ?? null,
        applied: {
          member_id: memberId,
          guest_label: label,
          ttl_minutes: ttlMinutes,
          max_turns: maxTurns,
          clamped,
          limits: {
            ttl_minutes_max: MAX_TTL_MINUTES,
            max_turns_max: MAX_TURNS_CAP,
          },
        },
        note: "이 토큰은 다시 조회할 수 없습니다. 지금 안전한 곳에 전달하세요.",
      },
      201,
      requestId,
    );
  }

  return fail(req, requestId, "token_collision", 500);
}

export async function adminList(
  req: Request,
  url: URL,
  requestId: string,
): Promise<Response> {
  const state = await adminState(req);
  if (state === "disabled") return fail(req, requestId, "admin_disabled", 503);
  if (state !== "ok") {
    limiterAuthFail.take(clientIp(req));
    return fail(req, requestId, "unauthorized", 401);
  }

  const status = (url.searchParams.get("status") ?? "all").toLowerCase();
  if (!["all", "active", "revoked", "expired"].includes(status)) {
    return fail(req, requestId, "invalid_status", 400);
  }
  const limit = asInt(url.searchParams.get("limit"), 1, 200, 50);

  let outcome: RpcResult;
  try {
    outcome = await db().rpc("guest_list_invites", {
      p_status: status,
      p_limit: limit,
    });
  } catch (err) {
    logError(requestId, "admin_list", err);
    return fail(req, requestId, "internal_error", 500);
  }
  if (outcome.error) {
    logError(requestId, "admin_list_rpc", outcome.error);
    return fail(req, requestId, "internal_error", 500);
  }

  const data = outcome.data as Record<string, unknown> | null;
  if (isInviteError(data)) return fail(req, requestId, data.error);
  if (!data || data.ok !== true) {
    logError(requestId, "admin_list_shape", "unexpected_payload");
    return fail(req, requestId, "internal_error", 500);
  }

  return json(
    req,
    {
      ok: true,
      status,
      count: Number(data.count ?? 0),
      invites: Array.isArray(data.invites) ? data.invites : [],
    },
    200,
    requestId,
  );
}

const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function adminRevoke(
  req: Request,
  url: URL,
  requestId: string,
): Promise<Response> {
  const state = await adminState(req);
  if (state === "disabled") return fail(req, requestId, "admin_disabled", 503);
  if (state !== "ok") {
    limiterAuthFail.take(clientIp(req));
    return fail(req, requestId, "unauthorized", 401);
  }

  let inviteId =
    (url.searchParams.get("id") ?? url.searchParams.get("invite_id") ?? "")
      .trim();
  let memberId = (url.searchParams.get("member_id") ?? "").trim();
  let roomId = (url.searchParams.get("room_id") ?? "").trim();
  let reason = cleanText(url.searchParams.get("reason"), 200);

  if (!inviteId && !memberId && !roomId) {
    const payload = await readJson(req);
    if (payload) {
      inviteId = typeof payload.invite_id === "string"
        ? payload.invite_id.trim()
        : "";
      memberId = typeof payload.member_id === "string"
        ? payload.member_id.trim()
        : "";
      roomId = typeof payload.room_id === "string"
        ? payload.room_id.trim()
        : "";
      reason = cleanText(payload.reason, 200) || reason;
    }
  }

  const selectors = [inviteId, memberId, roomId].filter((v) => v !== "");
  if (selectors.length !== 1) {
    return fail(req, requestId, "invalid_selector", 400);
  }
  if (inviteId && !UUID_RE.test(inviteId)) {
    return fail(req, requestId, "payload_invalid", 400);
  }
  if (memberId && !MUSE_MEMBERS.has(memberId)) {
    return fail(req, requestId, "invalid_member_id", 400);
  }
  if (roomId && roomId !== ROOM_DEFAULT) {
    // 킬스위치의 room 선택자는 이번 개방에서 넓히지 않았다(초대는 계속 hall 기본 발급).
    return fail(req, requestId, "room_forbidden", 403);
  }

  let outcome: RpcResult;
  try {
    outcome = await db().rpc("guest_revoke_invite", {
      p_invite_id: inviteId || null,
      p_member_id: memberId || null,
      p_room_id: roomId || null,
      p_reason: reason || null,
    });
  } catch (err) {
    logError(requestId, "admin_revoke", err);
    return fail(req, requestId, "internal_error", 500);
  }
  if (outcome.error) {
    logError(requestId, "admin_revoke_rpc", outcome.error);
    return fail(req, requestId, "internal_error", 500);
  }

  const data = outcome.data as Record<string, unknown> | null;
  if (isInviteError(data)) return fail(req, requestId, data.error);
  if (!data || data.ok !== true) {
    logError(requestId, "admin_revoke_shape", "unexpected_payload");
    return fail(req, requestId, "internal_error", 500);
  }

  return json(
    req,
    {
      ok: true,
      revoked_count: Number(data.revoked_count ?? 0),
      already_revoked: data.already_revoked === true,
    },
    200,
    requestId,
  );
}

// ─────────────────────────────────────────────────────────── 로그 ──
/** 본문·토큰·시크릿은 절대 로그에 남기지 않는다. */
function logError(requestId: string, stage: string, detail: unknown): void {
  let brief = "unknown";
  if (detail && typeof detail === "object") {
    const d = detail as Record<string, unknown>;
    brief = String(d.code ?? d.message ?? "object").slice(0, 200);
  } else if (typeof detail === "string") {
    brief = detail.slice(0, 200);
  }
  console.error(`[guest-bridge] ${requestId} ${stage} ${brief}`);
}

// ────────────────────────────────────────────────────────── 메인 ──
export async function handle(req: Request): Promise<Response> {
  const requestId = crypto.randomUUID();
  const method = req.method.toUpperCase();

  try {
    if (method === "OPTIONS") return preflight(req);

    const url = new URL(req.url);
    const route = resolveRoute(method, url.pathname);

    // 모든 요청에 대한 IP 단위 1차 제한
    const all = limiterAll.take("ip:" + clientIp(req));
    if (!all.ok) {
      return fail(req, requestId, "rate_limited", 429, {
        "retry-after": String(Math.ceil(all.retryAfterMs / 1000)),
      });
    }

    switch (route) {
      case "health":
        return json(
          req,
          {
            ok: true,
            service: "ai-office-guest-bridge",
            // 기본 방(기존 계약 유지) + 개방된 방 목록
            room: ROOM_DEFAULT,
            rooms: [...ROOMS],
            members: [...MUSE_MEMBERS],
            body_max_chars: BODY_MAX_CHARS,
            limits: {
              ttl_minutes_max: MAX_TTL_MINUTES,
              max_turns_max: MAX_TURNS_CAP,
            },
            time: new Date().toISOString(),
          },
          200,
          requestId,
        );
      case "guest_read":
        return await guestRead(req, url, requestId);
      case "guest_post":
        return await guestPost(req, url, requestId);
      case "admin_create":
        return await adminCreate(req, url, requestId);
      case "admin_list":
        return await adminList(req, url, requestId);
      case "admin_revoke":
        return await adminRevoke(req, url, requestId);
      case "method_not_allowed":
        return fail(req, requestId, "method_not_allowed", 405, {
          allow: "GET, POST, DELETE, OPTIONS",
        });
      default:
        return fail(req, requestId, "not_found_route", 404);
    }
  } catch (err) {
    logError(requestId, "unhandled", err);
    return fail(req, requestId, "internal_error", 500);
  }
}

// 검증(로컬 deno test)에서 서버를 띄우지 않기 위한 스위치.
// 배포 환경에서는 이 변수를 설정하지 않으므로 항상 서버가 뜬다.
if (env("GUEST_BRIDGE_NO_SERVE") !== "1") {
  Deno.serve(handle);
}
