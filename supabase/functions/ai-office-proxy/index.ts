/**
 * AI 오피스 중계 프록시 — Supabase Edge Function 완제품 (2/3)
 * ─────────────────────────────────────────────────────────────
 * 파일 위치(배포): supabase/functions/ai-office-proxy/index.ts
 * 런타임          : Deno (Supabase Edge Functions)
 * 대상 프로젝트   : ekadpdvatkfrakdzxzpm (틀 유지)
 *
 * 역할 (11명 통합 대회의실 · 지휘실·라운지 공용 개방 반영)
 *   - 프론트(대회의실)와 check.sh 가 DB 를 직접 만지지 않게 하고,
 *     모든 읽기/쓰기를 service_role 키를 쥔 이 함수가 대신 수행한다.
 *   - DB 접근은 01_reset_11member_schema.sql + 02_open_all_rooms_to_muse.sql 이
 *     정의한 RPC 3개로만 한다.
 *       office_list_messages / office_post_message / office_watch_messages
 *     (테이블 직접 insert/select 를 하지 않으므로 권한·검증이 DB 한 곳에 모인다.)
 *   - 비밀번호(평문)·토큰 서명키·service_role 키는 서버 시크릿으로만 존재한다.
 *
 * 관리자(초대 발급·목록·차단)의 역할 분담
 *   - 초대 관리는 이 프록시가 아니라 guest-bridge 의 /admin/* 이 단독 담당한다.
 *     (기존 private-bundle/index.html 이 이미 guest-bridge 의 /admin/invite,
 *      /admin/invite/revoke 를 직접 호출하므로 그 호환을 그대로 유지한다.)
 *   - 이 프록시는 "대화(읽기/쓰기)"만 담당하고 초대 토큰을 만들지 않는다.
 *     → 비밀값이 두 함수에 중복 저장되지 않고, 감사 로그도 한 곳(guest_invite_audit)에만 남는다.
 *
 * 배포
 *   1) Supabase 대시보드 → Edge Functions → Deploy a new function → Via Editor
 *      이름: ai-office-proxy / 아래 코드 전체 붙여넣기 → Deploy
 *   2) 같은 함수 Details → "Enforce JWT Verification" 을 OFF 로 저장
 *      (Authorization 없이 x-office-token / x-watch-secret 로만 인증하기 때문)
 *   3) Edge Functions → Secrets
 *        OFFICE_PASSCODE   대회의실 입장 비밀번호 (평문, 서버에만 보관)
 *        TOKEN_SECRET      발급 토큰 HMAC-SHA256 서명 키 (32자 이상 난수)
 *        WATCH_SECRET      check.sh 전용 시크릿 (32자 이상 난수)
 *        ALLOWED_ORIGINS   프론트 배포 주소, 쉼표 구분
 *                          (미설정 시 ALLOWED_ORIGIN → 그것도 없으면 https://yellow-ceo.github.io)
 *        OFFICE_BODY_MAX   (선택) 본문 상한 200~2000, 기본 2000
 *      SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY 는 런타임이 자동 주입한다.
 *
 * API (기존 private-bundle/index.html 과 동일한 계약)
 *   GET  /functions/v1/ai-office-proxy?last_id=<n>        헤더 x-watch-secret
 *        → { "messages": [ ... ] }
 *          sender_id='ceo' 이면서 id > last_id 인 행을 id 오름차순 최대 50건
 *          (기존 3개 방 hall/command/lounge 대상, last_id 미지정·비정수는 0)
 *
 *   POST /functions/v1/ai-office-proxy  { "action": "auth", "passcode": "..." }
 *        → { "token": "v1.<exp>.<sig>", "expires_at": "...", "expires_in": 43200 }
 *          실패 시 400ms 지연 후 401 (브루트포스 완화)
 *
 *   POST /functions/v1/ai-office-proxy  헤더 x-office-token
 *        { "action": "list", "after_id": <n> }
 *        → { "messages": [ ... ] }  항상 id 오름차순, 최대 200건
 *          after_id 0/생략(초기 로드)이면 최신 200건을 골라 오름차순으로,
 *          after_id > 0(증분 폴링)이면 id > after_id 인 행을 최대 200건.
 *
 *        { "action": "send", "room": "hall|command|lounge", "sender_id": "...",
 *          "body": "...", "reply_to_id": null | <n> }
 *        → { "message": { ... } }   201 Created
 *          11명 sender_id 전부 허용(대표님·피클팀 5·뮤즈팀 5).
 *          3개 방 모두 공용(2026-12-13 개방) — 뮤즈팀(muse_*)도 command/lounge 에 쓸 수 있다.
 *          없는 방은 400 invalid_room. DB 트리거가 같은 규칙을 한 번 더 강제한다.
 *          reply_to_id 는 같은 방의 글만 가리킬 수 있다.
 *
 * 응답 메시지 행(기존 컬럼 이름 유지)
 *   id, room, sender_id, sender_name, sender_badge, guest_invite_id,
 *   reply_to_id, body, created_at
 *   · 팀원 글: sender_name/sender_badge/guest_invite_id = null (프론트가 members 표기)
 *   · 뮤즈팀 초대 글: sender_name=guest_label, sender_badge='[✨ 뮤즈팀]', guest_invite_id=<uuid>
 *   · 이 프록시는 sender_name/sender_badge 를 payload 에서 읽지 않는다(위조 불가).
 *
 * 오류 응답은 모두 { "error": "<code>" } 이며 DB 내부 메시지는 서버 로그로만 남긴다.
 */

import { createClient, type SupabaseClient } from "jsr:@supabase/supabase-js@2";

/* ── 상수 ─────────────────────────────────────────────────── */

const DEFAULT_ALLOWED_ORIGIN = "https://yellow-ceo.github.io";

/** 11명 sender_id (DB members 와 동일해야 한다 — SQL 테스트가 고정) */
const PICKLE_SENDERS: ReadonlySet<string> = new Set([
  "norang",
  "lime",
  "yuza",
  "gamgyul",
  "orange",
]);

const MUSE_SENDERS: ReadonlySet<string> = new Set([
  "muse_norang",
  "muse_lime",
  "muse_yuza",
  "muse_gamgyul",
  "muse_orange",
  "bird_norang",
]);

const VALID_SENDERS: ReadonlySet<string> = new Set([
  "ceo",
  ...PICKLE_SENDERS,
  ...MUSE_SENDERS,
]);

const ROOMS: ReadonlySet<string> = new Set(["hall", "command", "lounge"]);
// 2026-12-13 개방: 3개 방 모두 11명 공용. 방별 발신 제한(뮤즈팀 hall 전용)은 제거됐다.

const TOKEN_TTL_SECONDS = 12 * 60 * 60; // 12시간
const LIST_LIMIT = 200;
const WATCH_LIMIT = 50;
const BODY_MAX_DEFAULT = 2000;
const AUTH_FAILURE_DELAY_MS = 400;
const MAX_REQUEST_BYTES = 16 * 1024;

/* ── 환경값 ───────────────────────────────────────────────── */

function env(name: string): string {
  try {
    return (Deno.env.get(name) ?? "").trim();
  } catch {
    return "";
  }
}

function bodyMax(): number {
  const n = Number(env("OFFICE_BODY_MAX"));
  if (!Number.isFinite(n)) return BODY_MAX_DEFAULT;
  const i = Math.floor(n);
  return i >= 200 && i <= 2000 ? i : BODY_MAX_DEFAULT;
}

function allowedOrigins(): string[] {
  const raw = env("ALLOWED_ORIGINS") || env("ALLOWED_ORIGIN");
  if (!raw) return [DEFAULT_ALLOWED_ORIGIN];
  const list = raw
    .split(",")
    .map((v) => v.trim())
    .filter((v) => /^https?:\/\/[a-z0-9.:-]+$/i.test(v) || v === "*");
  return list.length > 0 ? list : [DEFAULT_ALLOWED_ORIGIN];
}

/* ── CORS ─────────────────────────────────────────────────── */

/**
 * 허용 목록에 정확히 일치하는 Origin 에만 ACAO 를 붙인다.
 * 그 외에는 헤더를 생략해 브라우저가 응답을 읽지 못하게 한다(fail-closed).
 */
function corsHeaders(requestOrigin: string | null): Record<string, string> {
  const list = allowedOrigins();
  const headers: Record<string, string> = {
    "Access-Control-Allow-Headers":
      "authorization, x-client-info, apikey, content-type, x-office-token, x-watch-secret",
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Max-Age": "86400",
    "Vary": "Origin",
  };
  if (list.includes("*")) {
    headers["Access-Control-Allow-Origin"] = "*";
  } else if (requestOrigin && list.includes(requestOrigin)) {
    headers["Access-Control-Allow-Origin"] = requestOrigin;
  }
  return headers;
}

function json(
  body: unknown,
  status = 200,
  requestOrigin: string | null = null,
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders(requestOrigin),
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

function emptyResponse(
  status: number,
  requestOrigin: string | null = null,
): Response {
  return new Response(null, {
    status,
    headers: { ...corsHeaders(requestOrigin), "Cache-Control": "no-store" },
  });
}

/* ── 암호 유틸 ────────────────────────────────────────────── */

const encoder = new TextEncoder();

function toHex(bytes: Uint8Array): string {
  let out = "";
  for (const b of bytes) out += b.toString(16).padStart(2, "0");
  return out;
}

async function sha256(input: string): Promise<Uint8Array> {
  const digest = await crypto.subtle.digest("SHA-256", encoder.encode(input));
  return new Uint8Array(digest);
}

/**
 * 길이 차이로 응답 시간이 새지 않는 비교.
 * 두 값을 SHA-256 으로 접어 같은 길이(32바이트)로 만든 뒤 XOR 누적한다.
 */
async function timingSafeEqual(a: string, b: string): Promise<boolean> {
  const [ha, hb] = await Promise.all([sha256(a), sha256(b)]);
  let diff = 0;
  for (let i = 0; i < ha.length; i++) diff |= ha[i] ^ hb[i];
  return diff === 0;
}

/** secret 이 비어 있으면 항상 false (미설정 시 fail-closed) */
async function safeCompare(provided: string, secret: string): Promise<boolean> {
  if (!secret) return false;
  return await timingSafeEqual(provided, secret);
}

async function hmacHex(secret: string, message: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign(
    "HMAC",
    key,
    encoder.encode(message),
  );
  return toHex(new Uint8Array(signature));
}

/* ── 토큰 (v1.<exp>.<sig>) ────────────────────────────────── */

function nowSeconds(): number {
  return Math.floor(Date.now() / 1000);
}

async function issueToken(
  secret: string,
): Promise<{ token: string; expiresAt: number }> {
  const expiresAt = nowSeconds() + TOKEN_TTL_SECONDS;
  const payload = `v1.${expiresAt}`;
  const signature = await hmacHex(secret, payload);
  return { token: `${payload}.${signature}`, expiresAt };
}

async function verifyToken(
  token: string | null,
  secret: string,
): Promise<boolean> {
  if (!token || !secret) return false;

  const parts = token.trim().split(".");
  if (parts.length !== 3) return false;

  const [version, expRaw, signature] = parts;
  if (version !== "v1") return false;
  if (!/^\d{1,12}$/.test(expRaw)) return false;

  const expiresAt = Number(expRaw);
  if (!Number.isSafeInteger(expiresAt) || expiresAt <= nowSeconds()) {
    return false;
  }

  const expected = await hmacHex(secret, `v1.${expRaw}`);
  return await timingSafeEqual(signature.toLowerCase(), expected);
}

/* ── 입력 검증 ────────────────────────────────────────────── */

/** 음이 아닌 정수만 통과, 그 외에는 fallback */
function toNonNegativeInt(value: unknown, fallback: number): number {
  if (typeof value === "number") {
    return Number.isSafeInteger(value) && value >= 0 ? value : fallback;
  }
  if (typeof value === "string") {
    const raw = value.trim();
    if (!/^\d{1,18}$/.test(raw)) return fallback;
    const parsed = Number(raw);
    return Number.isSafeInteger(parsed) ? parsed : fallback;
  }
  return fallback;
}

/** 양의 정수만 통과, 그 외에는 null */
function toPositiveIntOrNull(value: unknown): number | null {
  const parsed = toNonNegativeInt(value, -1);
  return parsed > 0 ? parsed : null;
}

/** Unicode 코드 포인트 수 (= PostgreSQL char_length 와 같은 척도) */
function charLength(s: string): number {
  return Array.from(s).length;
}

/** 줄바꿈/탭/CR 만 허용. 다른 제어문자가 있으면 true */
function hasBadControls(s: string): boolean {
  // deno-lint-ignore no-control-regex
  return /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/.test(s);
}

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/** 클라이언트 IP 추정 — 플랫폼이 붙인 헤더 우선, XFF 는 마지막 값만. */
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

/** 인증 실패율 제한(인스턴스 메모리, 보조 방어선) */
const authFailures = new Map<string, number[]>();
function tooManyAuthFailures(ip: string, now = Date.now()): boolean {
  const from = now - 5 * 60_000;
  const arr = (authFailures.get(ip) ?? []).filter((t) => t > from);
  authFailures.set(ip, arr);
  return arr.length >= 20;
}
function noteAuthFailure(ip: string, now = Date.now()): void {
  const arr = authFailures.get(ip) ?? [];
  arr.push(now);
  authFailures.set(ip, arr);
  if (authFailures.size > 5000) {
    const from = now - 5 * 60_000;
    for (const [k, v] of authFailures) {
      const kept = v.filter((t) => t > from);
      if (kept.length === 0) authFailures.delete(k);
      else authFailures.set(k, kept);
    }
  }
}

/* ── DB 접근 (RPC 전용) ───────────────────────────────────── */

type RpcError = { message?: string; code?: string } | null;
type RpcResult = { data: unknown; error: RpcError };

interface Db {
  rpc(fn: string, args?: Record<string, unknown>): PromiseLike<RpcResult>;
}

let cachedClient: SupabaseClient | null = null;
let dbOverride: Db | null = null;

/** 검증 전용 주입 지점(프로덕션 경로에서는 호출되지 않는다) */
export function __setDbForTest(db: Db | null): void {
  dbOverride = db;
  cachedClient = null;
}

function db(): Db | null {
  if (dbOverride) return dbOverride;
  const url = env("SUPABASE_URL");
  const key = env("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) return null;
  if (!cachedClient) {
    cachedClient = createClient(url, key, {
      auth: { persistSession: false, autoRefreshToken: false },
      global: { headers: { "X-Client-Info": "ai-office-proxy-11" } },
    });
  }
  return cachedClient as unknown as Db;
}

/* ── 핸들러: check.sh 전용 조회 (GET) ─────────────────────── */

async function handleWatch(
  req: Request,
  url: URL,
  origin: string | null,
): Promise<Response> {
  const provided = (req.headers.get("x-watch-secret") ?? "").trim();
  if (!(await safeCompare(provided, env("WATCH_SECRET")))) {
    return json({ error: "unauthorized" }, 401, origin);
  }

  const client = db();
  if (!client) return json({ error: "server_misconfigured" }, 500, origin);

  const lastId = toNonNegativeInt(url.searchParams.get("last_id"), 0);

  let outcome: RpcResult;
  try {
    outcome = await client.rpc("office_watch_messages", {
      p_last_id: lastId,
      p_limit: WATCH_LIMIT,
    });
  } catch (err) {
    logError("watch", err);
    return json({ error: "db_error" }, 500, origin);
  }
  if (outcome.error) {
    logError("watch", outcome.error);
    return json({ error: "db_error" }, 500, origin);
  }

  const data = outcome.data as { ok?: boolean; messages?: unknown };
  if (!data || data.ok !== true) {
    logError("watch", "unexpected_payload");
    return json({ error: "db_error" }, 500, origin);
  }
  return json(
    { messages: Array.isArray(data.messages) ? data.messages : [] },
    200,
    origin,
  );
}

/* ── 핸들러: 프론트 (POST) ────────────────────────────────── */

async function handleAuth(
  payload: Record<string, unknown>,
  origin: string | null,
): Promise<Response> {
  const passcode = typeof payload.passcode === "string" ? payload.passcode : "";
  const officePasscode = env("OFFICE_PASSCODE");

  // 시크릿이 비어 있으면 누구도 통과시키지 않는다(fail-closed) + 원인을 로그로 남긴다.
  if (!officePasscode) {
    console.error("ai-office-proxy: OFFICE_PASSCODE is not set");
    return json({ error: "server_misconfigured" }, 500, origin);
  }

  const ok = passcode.trim().length > 0 &&
    (await safeCompare(passcode.trim(), officePasscode));

  if (!ok) {
    // 실패 응답 시간을 일정하게 만들어 비밀번호 추측을 어렵게 한다.
    await delay(AUTH_FAILURE_DELAY_MS);
    return json({ error: "invalid_passcode" }, 401, origin);
  }

  const tokenSecret = env("TOKEN_SECRET");
  if (!tokenSecret) {
    console.error("ai-office-proxy: TOKEN_SECRET is not set");
    return json({ error: "server_misconfigured" }, 500, origin);
  }

  const { token, expiresAt } = await issueToken(tokenSecret);
  return json(
    {
      token,
      expires_at: new Date(expiresAt * 1000).toISOString(),
      expires_in: TOKEN_TTL_SECONDS,
    },
    200,
    origin,
  );
}

async function handleList(
  payload: Record<string, unknown>,
  origin: string | null,
): Promise<Response> {
  const client = db();
  if (!client) return json({ error: "server_misconfigured" }, 500, origin);

  const afterId = toNonNegativeInt(payload.after_id, 0);

  let outcome: RpcResult;
  try {
    outcome = await client.rpc("office_list_messages", {
      p_after_id: afterId,
      p_limit: LIST_LIMIT,
    });
  } catch (err) {
    logError("list", err);
    return json({ error: "db_error" }, 500, origin);
  }
  if (outcome.error) {
    logError("list", outcome.error);
    return json({ error: "db_error" }, 500, origin);
  }

  const data = outcome.data as { ok?: boolean; messages?: unknown };
  if (!data || data.ok !== true) {
    logError("list", "unexpected_payload");
    return json({ error: "db_error" }, 500, origin);
  }
  return json(
    { messages: Array.isArray(data.messages) ? data.messages : [] },
    200,
    origin,
  );
}

async function handleSend(
  payload: Record<string, unknown>,
  origin: string | null,
): Promise<Response> {
  const client = db();
  if (!client) return json({ error: "server_misconfigured" }, 500, origin);

  const room = typeof payload.room === "string" ? payload.room.trim() : "";
  const senderId = typeof payload.sender_id === "string"
    ? payload.sender_id.trim()
    : "";
  const body = typeof payload.body === "string" ? payload.body.trim() : "";

  if (!ROOMS.has(room)) {
    return json({ error: "invalid_room" }, 400, origin);
  }
  if (!VALID_SENDERS.has(senderId)) {
    return json({ error: "invalid_sender_id" }, 400, origin);
  }
  // (개방) 예전에는 여기서 뮤즈팀의 command/lounge 발신을 403 room_forbidden 으로 막았다.
  //  이제 3개 방이 모두 11명 공용이므로 방 단위 발신 제한을 두지 않는다.
  //  방 접근 규칙이 다시 필요해지면 이 자리에서 MUSE_SENDERS 와 room 을 비교한다.
  if (body.length === 0) return json({ error: "empty_body" }, 400, origin);
  if (charLength(body) > bodyMax()) {
    return json({ error: "body_too_long", max_chars: bodyMax() }, 400, origin);
  }
  if (hasBadControls(body)) {
    return json({ error: "invalid_chars" }, 400, origin);
  }

  let replyToId: number | null = null;
  if (payload.reply_to_id !== null && payload.reply_to_id !== undefined) {
    replyToId = toPositiveIntOrNull(payload.reply_to_id);
    if (replyToId === null) {
      return json({ error: "invalid_reply_to_id" }, 400, origin);
    }
  }

  let outcome: RpcResult;
  try {
    outcome = await client.rpc("office_post_message", {
      p_room: room,
      p_sender_id: senderId,
      p_body: body,
      p_reply_to_id: replyToId,
    });
  } catch (err) {
    logError("send", err);
    return json({ error: "db_error" }, 500, origin);
  }
  if (outcome.error) {
    logError("send", outcome.error);
    return json({ error: "db_error" }, 500, origin);
  }

  const data = outcome.data as {
    ok?: boolean;
    error?: string;
    message?: unknown;
  };
  if (!data || data.ok !== true) {
    const code = typeof data?.error === "string" ? data.error : "db_error";
    return jsonErrorCode(code, origin);
  }
  return json({ message: data.message ?? null }, 201, origin);
}

/** DB RPC 가 돌려준 코드 → HTTP 상태·응답 */
function jsonErrorCode(code: string, origin: string | null): Response {
  // room_forbidden 은 개방 후 office_post_message 가 더 이상 돌려주지 않는다.
  // (구버전 DB 와의 호환을 위해 매핑만 남겨 둔다.)
  const status: Record<string, number> = {
    invalid_room: 400,
    invalid_sender_id: 400,
    room_forbidden: 403,
    empty_body: 400,
    body_too_long: 400,
    invalid_chars: 400,
    invalid_reply_to_id: 400,
    internal_error: 500,
  };
  return json({ error: code }, status[code] ?? 400, origin);
}

async function handleApi(
  req: Request,
  origin: string | null,
): Promise<Response> {
  const len = Number(req.headers.get("content-length") ?? "0");
  if (Number.isFinite(len) && len > MAX_REQUEST_BYTES) {
    return json({ error: "payload_invalid" }, 413, origin);
  }
  const text = await req.text();
  if (text.length > MAX_REQUEST_BYTES) {
    return json({ error: "payload_invalid" }, 413, origin);
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    return json({ error: "invalid_json" }, 400, origin);
  }

  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    return json({ error: "invalid_json" }, 400, origin);
  }
  const payload = parsed as Record<string, unknown>;

  const action = typeof payload.action === "string" ? payload.action : "";

  if (action === "auth") {
    const ip = clientIp(req);
    if (tooManyAuthFailures(ip)) {
      return json({ error: "too_many_attempts" }, 429, origin);
    }
    const res = await handleAuth(payload, origin);
    if (res.status === 401) noteAuthFailure(ip);
    return res;
  }

  const tokenOk = await verifyToken(
    req.headers.get("x-office-token"),
    env("TOKEN_SECRET"),
  );
  if (!tokenOk) return json({ error: "unauthorized" }, 401, origin);

  if (action === "list") return await handleList(payload, origin);
  if (action === "send") return await handleSend(payload, origin);

  return json({ error: "unknown_action" }, 400, origin);
}

/* ── 로그 ─────────────────────────────────────────────────── */
/** 본문·토큰·시크릿은 절대 로그에 남기지 않는다(코드/메시지 앞부분만). */
function logError(stage: string, detail: unknown): void {
  let brief = "unknown";
  if (detail && typeof detail === "object") {
    const d = detail as Record<string, unknown>;
    brief = String(d.code ?? d.message ?? "object").slice(0, 200);
  } else if (typeof detail === "string") {
    brief = detail.slice(0, 200);
  }
  console.error(`[ai-office-proxy] ${stage} ${brief}`);
}

/* ── 엔트리포인트 ─────────────────────────────────────────── */

export async function handleRequest(req: Request): Promise<Response> {
  const origin = req.headers.get("origin");

  if (req.method === "OPTIONS") return emptyResponse(204, origin);

  try {
    const url = new URL(req.url);
    const path = url.pathname.replace(/\/+$/, "");

    if (req.method === "GET") {
      if (path.endsWith("/health")) {
        return json(
          {
            ok: true,
            service: "ai-office-proxy",
            room_set: ["hall", "command", "lounge"],
          },
          200,
          origin,
        );
      }
      return await handleWatch(req, url, origin);
    }
    if (req.method === "POST") {
      return await handleApi(req, origin);
    }
    return new Response(null, {
      status: 405,
      headers: {
        ...corsHeaders(origin),
        "Allow": "GET, POST, OPTIONS",
        "Cache-Control": "no-store",
      },
    });
  } catch (err) {
    console.error(
      "ai-office-proxy: unhandled error",
      err instanceof Error ? err.message : String(err),
    );
    return json({ error: "server_error" }, 500, origin);
  }
}

// 검증(로컬 deno test)에서 서버를 띄우지 않기 위한 스위치.
// 배포 환경에서는 이 변수를 설정하지 않으므로 항상 서버가 뜬다.
if (Deno.env.get("AI_OFFICE_PROXY_NO_SERVE") !== "1") {
  Deno.serve(handleRequest);
}
