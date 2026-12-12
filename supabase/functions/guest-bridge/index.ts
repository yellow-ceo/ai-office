// ============================================================================
// AI 오피스 · 외부 게스트 초대 백엔드 (2/2)
//   guest-bridge/index.ts  — Supabase Edge Function
//   작성: 라임 차장 (2026-12-12) / 요청: 부장 피클 · 확정: 대표님(선택지 A)
//
// [역할]
//   외부 AI/에이전트가 대회의실(hall)에 직접 들어오지 못하게 하고,
//   초대 1건당 발급된 collab_<id> 방만 읽고 쓰게 하는 유일한 통로.
//   DB 접근은 01_guest_invite_schema.sql 의 RPC 2개로만 한다
//   (guest_read_messages / guest_post_message). 즉 이 파일이 뚫려도
//   DB가 방·턴·만료·차단을 다시 검증한다(이중 방어).
//
// [배포]
//   supabase functions deploy guest-bridge --no-verify-jwt --project-ref ekadpdvatkfrakdzxzpm
//   supabase secrets set ADMIN_SECRET='<32자 이상 난수>' \
//                         ALLOWED_ORIGINS='https://yellow-ceo.github.io,https://ai-office.pages.dev'
//   * SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY 는 런타임이 자동 주입한다.
//   * ALLOWED_ORIGINS 가 비어 있으면 브라우저 호출은 전부 차단된다(CORS 미허용).
//     guest.html 을 올릴 도메인을 반드시 넣는다. 서버→서버 에이전트 호출은 영향 없다.
//   * --no-verify-jwt 인 이유: 게스트는 Supabase 사용자가 아니라 초대 토큰만 가진다.
//     따라서 게이트웨이 JWT 검증 대신 이 함수가 모든 요청을 자체 검증한다.
//     (guestRead/guestPost 의 토큰 검증과 adminState 의 시크릿 검증을 우회하는 경로는 없다.)
//
// [엔드포인트]
//   GET    /guest/read?after_id=&limit=      게스트: 자기 방 메시지 읽기
//   POST   /guest/post  {body}               게스트: 자기 방에 1턴 게시
//   POST   /admin/invite {guest_label,...}   관리자: 초대 발급(원문 토큰 1회 반환)
//   GET    /admin/invite?status=&limit=      관리자: 초대 목록/상태
//   POST   /admin/invite/revoke {invite_id}  관리자: 즉시 차단(Kill Switch)
//   DELETE /admin/invite?id=                 관리자: 위와 동일(별칭)
//   GET    /health                           상태 확인
//
// [보안 원칙]
//   · 토큰 원문은 DB에 없다(SHA-256 only). 응답·로그에도 남기지 않는다.
//   · 관리자 시크릿은 SHA-256 다이제스트 상수시간 비교(길이 누출 없음).
//   · 모든 오류 응답은 코드+고정 문구만. 내부 예외 메시지/스택/SQL은 노출 금지.
//   · CORS는 ALLOWED_ORIGINS 화이트리스트 정확 일치 + Vary: Origin.
//   · 요청 본문 크기·글자 수·제어문자·민감 패턴을 DB 호출 전에 거른다.
// ============================================================================

import { createClient } from "npm:@supabase/supabase-js@2";

// ────────────────────────────────────────────────────────────── 환경 설정 ──
const DEFAULT_BODY_MAX = 2000;
const DEFAULT_TTL_MIN = 120;
const MIN_TTL_MIN = 5;
const MAX_TTL_MIN = 1440;
const DEFAULT_MAX_TURNS = 10;
const MAX_TURNS_CAP = 50;
const MAX_BODY_BYTES = 16 * 1024; // 요청 JSON 전체 상한
const MAX_LABEL_LEN = 40;
const TOKEN_RE = /^gi_[A-Za-z0-9_-]{43}$/; // "gi_" + base64url(32B)
const ROOM_RE = /^collab_[a-z0-9]{8,32}$/;

function env(name: string): string {
  try {
    return (Deno.env.get(name) ?? "").trim();
  } catch {
    return "";
  }
}

function bodyMax(): number {
  const n = Number(env("GUEST_BODY_MAX"));
  return Number.isFinite(n) && n >= 200 && n <= 8000
    ? Math.floor(n)
    : DEFAULT_BODY_MAX;
}

function allowedOrigins(): string[] {
  return env("ALLOWED_ORIGINS")
    .split(",")
    .map((s) => s.trim())
    .filter((s) => /^https?:\/\/[a-z0-9.\-:]+$/i.test(s));
}

// ────────────────────────────────────────────────────────────────── 타입 ──
type RpcOutcome = {
  data: unknown;
  error: { message?: string; code?: string } | null;
};

interface Db {
  rpc(fn: string, args?: Record<string, unknown>): PromiseLike<RpcOutcome>;
  // PostgREST 체인은 얕은 any로 둔다(테이블별 제네릭 타입은 이 파일 범위 밖).
  // deno-lint-ignore no-explicit-any
  from(table: string): any;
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

/** DB RPC가 돌려주는 상태 코드(문자열) → HTTP 상태 */
const ERROR_STATUS: Record<string, number> = {
  invalid_token: 401,
  invite_revoked: 403,
  invite_expired: 403,
  room_mismatch: 403,
  turn_limit: 429,
  rate_limited: 429,
  empty_body: 400,
  too_long: 413,
  invalid_chars: 400,
  room_taken: 409,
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
  room_mismatch: "이 초대는 해당 방에 접근할 수 없습니다.",
  turn_limit: "허용된 작성 횟수를 모두 사용했습니다. 읽기는 계속 가능합니다.",
  rate_limited: "요청이 너무 잦습니다. 잠시 뒤 다시 시도해 주세요.",
  empty_body: "본문이 비어 있습니다.",
  too_long: "본문이 너무 깁니다. 길이를 줄여 주세요.",
  invalid_chars: "허용되지 않는 제어문자가 포함되어 있습니다.",
  blocked_secret:
    "API 키·비밀번호로 보이는 문자열이 있어 전송할 수 없습니다. 해당 부분을 지우고 다시 시도해 주세요.",
  blocked_pii:
    "개인정보(주민등록번호·카드번호·전화번호)로 보이는 값이 있어 전송할 수 없습니다. 해당 부분을 지우고 다시 시도해 주세요.",
  payload_invalid: "요청 형식이 올바르지 않습니다.",
  room_taken:
    "이미 사용 중인 room_id입니다. 비워 두면 새 방을 자동 발급합니다.",
  unauthorized: "인증이 필요합니다.",
  admin_disabled: "관리자 기능이 설정되지 않았습니다.",
  not_found: "없는 경로입니다.",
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
  if (origin) {
    h.set("access-control-allow-origin", origin);
  }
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
  if (extra) { for (const [k, v] of Object.entries(extra)) h.set(k, v); }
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

/** collab_ + 12자(혼동되는 0/o/1/l 제외). ROOM_RE를 만족한다. */
function newRoomId(): string {
  const alphabet = "abcdefghijkmnpqrstuvwxyz23456789";
  const bytes = new Uint8Array(12);
  crypto.getRandomValues(bytes);
  let s = "";
  for (const b of bytes) s += alphabet[b % alphabet.length];
  return "collab_" + s;
}

function bearer(req: Request): string {
  const raw = req.headers.get("authorization") ?? "";
  const m = /^Bearer\s+(.+)$/i.exec(raw.trim());
  return m ? m[1].trim() : "";
}

/**
 * 클라이언트 IP 추정.
 * X-Forwarded-For의 "첫 값"은 클라이언트가 임의로 넣을 수 있으므로 신뢰하지 않는다.
 * 플랫폼이 붙여 주는 헤더(cf-connecting-ip, x-real-ip)를 먼저 보고,
 * XFF는 마지막(가장 가까운 프록시가 추가한) 값만 쓴다.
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

/** 줄바꿈/탭/CR만 허용. 나머지 제어문자가 있으면 true */
function hasBadControls(s: string): boolean {
  // deno-lint-ignore no-control-regex
  return /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/.test(s);
}

// ───────────────────────────────────────────────────── 간이 Rate Limit ──
/**
 * 슬라이딩 윈도우. Edge Function 인스턴스 메모리에만 존재하므로
 * "인스턴스별" 제한이다. 인스턴스가 여러 개면 총량은 늘어난다.
 * 그래서 최종 방어선은 DB의 min_post_interval_seconds(§5)와 턴 상한이다.
 * (다중 인스턴스 정밀 제한이 필요하면 Upstash Redis 등 외부 저장소로 교체)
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
const limiterPost = new SlidingWindow(12, 60_000); // 게스트 게시/토큰/분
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
}

function db(): Db {
  if (testDb) return testDb;
  if (cachedDb) return cachedDb;
  const url = env("SUPABASE_URL");
  const key = env("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) throw new Error("supabase_env_missing");
  cachedDb = createClient(url, key, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { "x-application-name": "ai-office-guest-bridge" } },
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
    if (tail === "invite") {
      if (method === "POST") return "admin_create";
      if (method === "GET") return "admin_list";
      if (method === "DELETE") return "admin_revoke";
      return "method_not_allowed";
    }
    if (tail === "invite/revoke") {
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
  if (Number.isFinite(len) && len > MAX_BODY_BYTES) return null;
  const text = await req.text();
  if (text.length > MAX_BODY_BYTES) return null;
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
  const n = typeof v === "number" ? v : Number(v);
  if (!Number.isFinite(n)) return dflt;
  const i = Math.floor(n);
  return i < min ? min : i > max ? max : i;
}

function safeStr(v: unknown, max: number): string {
  if (typeof v !== "string") return "";
  // 제어문자 제거 후 길이 제한(라벨·사유 등 사람이 읽는 값)
  // deno-lint-ignore no-control-regex
  return v.replace(/[\u0000-\u001F\u007F]/g, " ").trim().slice(0, max);
}

type AdminState = "ok" | "disabled" | "unauthorized";

async function adminState(req: Request): Promise<AdminState> {
  const secret = env("ADMIN_SECRET");
  if (!secret || secret.length < 16) return "disabled";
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

  // room_id/room 파라미터는 "검증용"으로만 DB에 넘긴다. 토큰의 방과 다르면
  // DB가 room_mismatch를 돌려주고, 이 함수는 403으로 응답한다(방 강제 고정).
  const requestedRoom = url.searchParams.get("room_id") ??
    url.searchParams.get("room") ?? null;

  let outcome: RpcOutcome;
  try {
    outcome = await db().rpc("guest_read_messages", {
      p_token_hash: tokenHash,
      p_after_id: afterId,
      p_limit: limit,
      p_room_id: requestedRoom,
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
  if (requestedRoom && requestedRoom !== roomId) {
    return fail(req, requestId, "room_mismatch");
  }

  const max = Number(invite.max_turns ?? 0);
  const used = Number(invite.used_turns ?? 0);
  const remaining = Number(invite.remaining_turns ?? Math.max(0, max - used));

  return json(
    req,
    {
      ok: true,
      room: { id: roomId, guest_label: String(invite.guest_label ?? "") },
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
  if (text.length > bodyMax()) return fail(req, requestId, "too_long");
  if (hasBadControls(text)) return fail(req, requestId, "invalid_chars");

  const hit = scanSensitive(text);
  if (hit === "secret") return fail(req, requestId, "blocked_secret", 422);
  if (hit === "pii") return fail(req, requestId, "blocked_pii", 422);

  const requestedRoom = url.searchParams.get("room_id") ??
    url.searchParams.get("room") ?? null;

  let outcome: RpcOutcome;
  try {
    outcome = await db().rpc("guest_post_message", {
      p_token_hash: tokenHash,
      p_body: text,
      p_room_id: requestedRoom,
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
const ADMIN_SELECT =
  "id, token_prefix, room_id, guest_label, max_turns, used_turns, expires_at, revoked, revoked_at, revoked_reason, created_at, last_post_at, last_read_at, created_by";

function shapeInvite(row: Record<string, unknown>): Record<string, unknown> {
  const max = Number(row.max_turns ?? 0);
  const used = Number(row.used_turns ?? 0);
  return {
    id: row.id,
    token_prefix: row.token_prefix,
    room_id: row.room_id,
    guest_label: row.guest_label,
    max_turns: max,
    used_turns: used,
    remaining_turns: Math.max(0, max - used),
    expires_at: row.expires_at,
    revoked: row.revoked === true,
    revoked_at: row.revoked_at ?? null,
    revoked_reason: row.revoked_reason ?? null,
    created_at: row.created_at,
    created_by: row.created_by ?? null,
    last_post_at: row.last_post_at ?? null,
    last_read_at: row.last_read_at ?? null,
  };
}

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

  const label = safeStr(payload.guest_label ?? payload.label, MAX_LABEL_LEN);
  if (!label) return fail(req, requestId, "payload_invalid", 400);

  const maxTurns = asInt(
    payload.max_turns,
    1,
    MAX_TURNS_CAP,
    DEFAULT_MAX_TURNS,
  );
  const ttlMin = asInt(
    payload.ttl_minutes,
    MIN_TTL_MIN,
    MAX_TTL_MIN,
    DEFAULT_TTL_MIN,
  );
  const interval = asInt(payload.min_post_interval_seconds, 0, 60, 3);
  const createdBy = safeStr(payload.created_by, 40) || "admin";

  const room = safeStr(payload.room_id, 40);
  if (room && !ROOM_RE.test(room)) {
    return fail(req, requestId, "payload_invalid", 400);
  }

  const expiresAt = new Date(Date.now() + ttlMin * 60_000).toISOString();
  const client = db();

  for (let attempt = 0; attempt < 2; attempt++) {
    const token = newInviteToken();
    const tokenHash = await sha256Hex(token);
    const roomId = room || newRoomId();

    const { data, error } = await client
      .from("guest_invites")
      .insert({
        token_hash: tokenHash,
        token_prefix: tokenHash.slice(0, 8),
        room_id: roomId,
        guest_label: label,
        max_turns: maxTurns,
        min_post_interval_seconds: interval,
        expires_at: expiresAt,
        created_by: createdBy,
      })
      .select(ADMIN_SELECT)
      .single();

    if (error) {
      // 방이 이미 쓰였으면 한 번만 새 방으로 재시도
      const code = String((error as { code?: string }).code ?? "");
      if (code === "23505" && !room && attempt === 0) continue;
      if (code === "23505" && room) {
        return fail(req, requestId, "payload_invalid", 409);
      }
      logError(requestId, "admin_create", error);
      return fail(req, requestId, "internal_error", 500);
    }

    return json(
      req,
      {
        ok: true,
        // 토큰 원문은 이 응답에서만 1회 노출한다. DB에는 해시만 남는다.
        token,
        invite: shapeInvite((data ?? {}) as Record<string, unknown>),
        note: "이 토큰은 다시 조회할 수 없습니다. 지금 안전한 곳에 전달하세요.",
      },
      201,
      requestId,
    );
  }

  return fail(req, requestId, "internal_error", 500);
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
    return fail(req, requestId, "payload_invalid", 400);
  }
  const limit = asInt(url.searchParams.get("limit"), 1, 200, 50);
  const nowIso = new Date().toISOString();

  let q = db().from("guest_invites").select(ADMIN_SELECT);
  if (status === "active") q = q.eq("revoked", false).gt("expires_at", nowIso);
  else if (status === "revoked") q = q.eq("revoked", true);
  else if (status === "expired") {
    q = q.eq("revoked", false).lte("expires_at", nowIso);
  }

  const { data, error } = await q.order("created_at", { ascending: false })
    .limit(limit);
  if (error) {
    logError(requestId, "admin_list", error);
    return fail(req, requestId, "internal_error", 500);
  }

  const rows = Array.isArray(data) ? data : [];
  return json(
    req,
    {
      ok: true,
      count: rows.length,
      invites: rows.map((r: Record<string, unknown>) => shapeInvite(r)),
    },
    200,
    requestId,
  );
}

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
  let roomId = (url.searchParams.get("room_id") ?? "").trim();
  let reason = safeStr(url.searchParams.get("reason"), 200);

  if (!inviteId && !roomId) {
    const payload = await readJson(req);
    if (payload) {
      inviteId = safeStr(payload.invite_id, 64);
      roomId = safeStr(payload.room_id, 40);
      reason = safeStr(payload.reason, 200) || reason;
    }
  }
  const uuidRe =
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
  if (inviteId && !uuidRe.test(inviteId)) {
    return fail(req, requestId, "payload_invalid", 400);
  }
  if (!inviteId && roomId && !ROOM_RE.test(roomId)) {
    return fail(req, requestId, "payload_invalid", 400);
  }
  if (!inviteId && !roomId) return fail(req, requestId, "payload_invalid", 400);

  const client = db();
  let findQ = client.from("guest_invites").select(ADMIN_SELECT);
  findQ = inviteId ? findQ.eq("id", inviteId) : findQ.eq("room_id", roomId);
  const found = await findQ.maybeSingle();

  if (found.error) {
    logError(requestId, "admin_revoke_lookup", found.error);
    return fail(req, requestId, "internal_error", 500);
  }
  if (!found.data) return fail(req, requestId, "not_found", 404);

  const row = found.data as Record<string, unknown>;
  if (row.revoked === true) {
    return json(
      req,
      { ok: true, already_revoked: true, invite: shapeInvite(row) },
      200,
      requestId,
    );
  }

  const { data, error } = await client
    .from("guest_invites")
    .update({
      revoked: true,
      revoked_at: new Date().toISOString(),
      revoked_reason: reason || "revoked_by_admin",
    })
    .eq("id", row.id)
    .select(ADMIN_SELECT)
    .single();

  if (error) {
    logError(requestId, "admin_revoke", error);
    return fail(req, requestId, "internal_error", 500);
  }

  return json(
    req,
    {
      ok: true,
      already_revoked: false,
      invite: shapeInvite((data ?? {}) as Record<string, unknown>),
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
        return fail(req, requestId, "not_found", 404);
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
