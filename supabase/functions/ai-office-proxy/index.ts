/**
 * AI 오피스 중계 프록시 — Supabase Edge Function 완제품
 * ─────────────────────────────────────────────────────────────
 * 파일 위치: supabase/functions/ai-office-proxy/index.ts
 * 런타임   : Deno (Supabase Edge Functions) / jsr:@supabase/supabase-js@2
 *
 * 역할
 *   - 프론트(대회의실)와 check.sh 가 DB 를 직접 만지지 않게 하고,
 *     모든 읽기/쓰기를 service_role 키를 쥔 이 함수가 대신 수행한다.
 *   - 비밀번호(평문)·토큰 서명키·service_role 키는 서버 시크릿으로만 존재한다.
 *
 * 배포
 *   1) Supabase 대시보드 → Edge Functions → Deploy a new function → Via Editor
 *      이름: ai-office-proxy / 아래 코드 전체 붙여넣기 → Deploy
 *   2) 같은 함수 Details → "Enforce JWT Verification" 을 OFF 로 저장
 *      (Authorization 헤더 없이 x-office-token / x-watch-secret 로만 인증하기 때문)
 *   3) Edge Functions → Secrets 에 아래 값 등록
 *        OFFICE_PASSCODE   대회의실 입장 비밀번호 (평문, 서버에만 보관)
 *        TOKEN_SECRET      발급 토큰 HMAC-SHA256 서명 키 (32자 이상 난수 권장)
 *        WATCH_SECRET      check.sh 전용 시크릿 (32자 이상 난수 권장)
 *        ALLOWED_ORIGIN    프론트 배포 주소 (미설정 시 https://yellow-ceo.github.io)
 *                          여러 개면 쉼표로 구분, "*" 는 전체 허용(테스트 전용)
 *      SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY 는 런타임이 자동 주입한다.
 *
 * API
 *   GET  /functions/v1/ai-office-proxy?last_id=<n>        헤더 x-watch-secret
 *        → { "messages": [ ... ] }
 *          sender_id='ceo' 이면서 id > last_id 인 행을 id 오름차순 최대 50건
 *          (last_id 미지정·비정수는 0으로 처리, 시크릿 불일치·미설정은 401)
 *
 *   POST /functions/v1/ai-office-proxy  { "action": "auth", "passcode": "..." }
 *        → { "token": "v1.<exp>.<sig>", "expires_at": "<ISO8601 UTC>", "expires_in": 43200 }
 *          실패 시 400ms 지연 후 401 (브루트포스 완화)
 *
 *   POST /functions/v1/ai-office-proxy  헤더 x-office-token
 *        { "action": "list", "after_id": <n> }
 *        → { "messages": [ ... ] }  항상 id 오름차순, 최대 200건
 *          after_id 가 없거나 0(초기 로드)이면 가장 최신 200건을 골라 오름차순으로 반환,
 *          after_id > 0(증분 폴링)이면 id > after_id 인 행을 오름차순으로 최대 200건 반환
 *        { "action": "send", "room": "...", "sender_id": "...", "body": "...", "reply_to_id": null | <n> }
 *        → { "message": { ... } }
 *
 * 방(room) 화이트리스트
 *   - 기존 3개 방: hall / command / lounge
 *   - 외부 협업방: collab_[a-z0-9]{8,32}  (guest-bridge 가 발급하는 게스트 전용 방)
 *     · 대표님·팀원은 collab_ 방에 초기 안건과 후속 답글을 쓸 수 있다.
 *     · sender_id='guest' 는 이 프록시로 절대 쓸 수 없다(게스트 글은 guest-bridge 의
 *       guest_post_message() RPC 로만 들어간다).
 *
 * 응답 행(sender_name / sender_badge / guest_invite_id)
 *   - 게스트 글은 sender_name=guest_label, sender_badge='[외부 게스트]', guest_invite_id=<uuid>
 *   - 팀원 글은 세 컬럼이 모두 null (DB CHECK 로 고정) → 프론트가 MEMBERS 표기를 쓴다.
 *   - 이 프록시는 쓰기 시 위 세 컬럼을 **payload 에서 읽지 않는다**(배지·이름 위조 불가).
 *     게스트 행은 DB 트리거가 RPC 외 INSERT 를 거부하므로 service_role 로도 우회할 수 없다.
 *
 * 오류 응답은 모두 { "error": "<code>" } 형태이며, DB 내부 메시지는 서버 로그로만 남긴다.
 */

// 배포 환경이 jsr: 임포트를 읽지 못하면 아래 줄을
//   import { createClient, type SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2";
// 로 바꾸면 동일하게 동작한다.
import { createClient, type SupabaseClient } from "jsr:@supabase/supabase-js@2";

/* ── 상수 ─────────────────────────────────────────────────── */

const DEFAULT_ALLOWED_ORIGIN = "https://yellow-ceo.github.io";

const TABLE = "messages";

// sender_name / sender_badge / guest_invite_id 는 01_guest_invite_schema.sql 이 추가한
// 게스트 표기 컬럼이다. 기존 배포본은 세 컬럼을 무시하므로 함께 내려도 호환이 깨지지 않는다.
const MESSAGE_COLUMNS =
  "id, room, sender_id, sender_name, sender_badge, guest_invite_id, reply_to_id, body, created_at";

/** 기존 3개 방 (check.sh·구버전 화면과 약속된 방) */
const BASE_ROOMS: ReadonlySet<string> = new Set(["hall", "command", "lounge"]);
/** guest-bridge / 01_guest_invite_schema.sql 과 같은 형식의 외부 협업방 */
const COLLAB_ROOM_RE = /^collab_[a-z0-9]{8,32}$/;

const VALID_SENDERS: ReadonlySet<string> = new Set([
  "ceo",
  "norang",
  "lime",
  "yuza",
  "gamgyul",
  "orange",
]);

/** hall·command·lounge 또는 collab_<8~32자 소문자/숫자> 만 통과 */
function isAllowedRoom(room: string): boolean {
  return BASE_ROOMS.has(room) || COLLAB_ROOM_RE.test(room);
}

const TOKEN_TTL_SECONDS = 12 * 60 * 60; // 12시간
const WATCH_LIMIT = 50;
const LIST_LIMIT = 200;
const BODY_MAX_LENGTH = 1000;
const AUTH_FAILURE_DELAY_MS = 400;
const WATCH_SENDER = "ceo";

/* ── 환경값 ───────────────────────────────────────────────── */

function env(name: string): string {
  return (Deno.env.get(name) ?? "").trim();
}

function allowedOrigins(): string[] {
  const raw = env("ALLOWED_ORIGIN") || DEFAULT_ALLOWED_ORIGIN;
  const list = raw
    .split(",")
    .map((v) => v.trim())
    .filter((v) => v.length > 0);
  return list.length > 0 ? list : [DEFAULT_ALLOWED_ORIGIN];
}

/* ── CORS ─────────────────────────────────────────────────── */

function corsHeaders(requestOrigin: string | null): Record<string, string> {
  const list = allowedOrigins();
  let allowOrigin: string;

  if (list.includes("*")) {
    allowOrigin = "*";
  } else if (requestOrigin && list.includes(requestOrigin)) {
    allowOrigin = requestOrigin;
  } else {
    allowOrigin = list[0];
  }

  return {
    "Access-Control-Allow-Origin": allowOrigin,
    "Access-Control-Allow-Headers":
      "authorization, x-client-info, apikey, content-type, x-office-token, x-watch-secret",
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Max-Age": "86400",
    "Vary": "Origin",
  };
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
 * 길이에 따른 조기 반환(early return)이 없는 상수시간 비교.
 * 두 값을 먼저 SHA-256 으로 접어 같은 길이(32바이트)로 만든 뒤 비교하므로
 * 입력 길이 차이도 응답 시간으로 새지 않는다.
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

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/* ── DB 클라이언트 ────────────────────────────────────────── */

let cachedClient: SupabaseClient | null = null;

function db(): SupabaseClient | null {
  if (dbOverride) return dbOverride;
  const url = env("SUPABASE_URL");
  const key = env("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) return null;
  if (!cachedClient) {
    cachedClient = createClient(url, key, {
      auth: { persistSession: false, autoRefreshToken: false },
      global: { headers: { "X-Client-Info": "ai-office-proxy" } },
    });
  }
  return cachedClient;
}

/* ── 핸들러: check.sh 전용 조회 (GET) ─────────────────────── */

async function handleWatch(
  req: Request,
  url: URL,
  origin: string | null,
): Promise<Response> {
  const provided = req.headers.get("x-watch-secret") ?? "";
  if (!(await safeCompare(provided.trim(), env("WATCH_SECRET")))) {
    return json({ error: "unauthorized" }, 401, origin);
  }

  const client = db();
  if (!client) return json({ error: "server_misconfigured" }, 500, origin);

  const lastId = toNonNegativeInt(url.searchParams.get("last_id"), 0);

  // check.sh 는 기존 3개 방의 대표님 지시·보고만 감시한다.
  // collab_ 방 발언이 섞이면 기존 자동화의 판정이 흔들리므로 방을 명시적으로 고정한다.
  const { data, error } = await client
    .from(TABLE)
    .select(MESSAGE_COLUMNS)
    .gt("id", lastId)
    .eq("sender_id", WATCH_SENDER)
    .in("room", [...BASE_ROOMS])
    .order("id", { ascending: true })
    .limit(WATCH_LIMIT);

  if (error) {
    console.error("ai-office-proxy: watch query failed", error.message);
    return json({ error: "db_error" }, 500, origin);
  }
  return json({ messages: data ?? [] }, 200, origin);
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
  const initialLoad = afterId === 0;

  // 초기 로드: id ASC + LIMIT 200 으로는 전체가 200건을 넘을 때 "가장 오래된" 200건만
  // 오므로 최근 대화가 잘린다. 그래서 DESC 로 최신 200건을 받은 뒤 오름차순으로 뒤집는다.
  // 증분 폴링: id > afterId 를 오름차순으로 200건씩 따라가야 빠진 구간 없이 이어진다.
  const base = client.from(TABLE).select(MESSAGE_COLUMNS);
  const { data, error } = initialLoad
    ? await base.order("id", { ascending: false }).limit(LIST_LIMIT)
    : await base.gt("id", afterId).order("id", { ascending: true }).limit(
      LIST_LIMIT,
    );

  if (error) {
    console.error("ai-office-proxy: list failed", error.message);
    return json({ error: "db_error" }, 500, origin);
  }

  const messages = data ?? [];
  return json(
    { messages: initialLoad ? [...messages].reverse() : messages },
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

  if (!isAllowedRoom(room)) {
    return json({ error: "invalid_room" }, 400, origin);
  }
  if (!VALID_SENDERS.has(senderId)) {
    return json({ error: "invalid_sender_id" }, 400, origin);
  }
  if (body.length === 0) return json({ error: "empty_body" }, 400, origin);
  if (body.length > BODY_MAX_LENGTH) {
    return json({ error: "body_too_long" }, 400, origin);
  }

  let replyToId: number | null = null;
  if (payload.reply_to_id !== null && payload.reply_to_id !== undefined) {
    replyToId = toPositiveIntOrNull(payload.reply_to_id);
    if (replyToId === null) {
      return json({ error: "invalid_reply_to_id" }, 400, origin);
    }
  }

  // sender_name·sender_badge·guest_invite_id 는 payload 와 무관하게 넣지 않는다.
  //  · 팀원 글: DB CHECK(messages_guest_badge_chk)가 세 컬럼 null 을 강제한다.
  //  · 게스트 글: sender_id='guest' 가 VALID_SENDERS 에 없어 여기로는 들어올 수 없고,
  //    DB 트리거가 guest_post_message() 외의 게스트 INSERT 를 거부한다.
  // 즉, 클라이언트가 배지나 게스트 이름을 위조할 경로가 없다.
  const { data, error } = await client
    .from(TABLE)
    .insert({
      room,
      sender_id: senderId,
      body,
      reply_to_id: replyToId,
    })
    .select(MESSAGE_COLUMNS)
    .single();

  if (error) {
    console.error("ai-office-proxy: send failed", error.message);
    return json({ error: "db_error" }, 500, origin);
  }
  return json({ message: data }, 200, origin);
}

async function handleApi(
  req: Request,
  origin: string | null,
): Promise<Response> {
  let parsed: unknown;
  try {
    parsed = await req.json();
  } catch {
    return json({ error: "invalid_json" }, 400, origin);
  }

  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    return json({ error: "invalid_json" }, 400, origin);
  }
  const payload = parsed as Record<string, unknown>;

  const action = typeof payload.action === "string" ? payload.action : "";

  if (action === "auth") return await handleAuth(payload, origin);

  const tokenOk = await verifyToken(
    req.headers.get("x-office-token"),
    env("TOKEN_SECRET"),
  );
  if (!tokenOk) return json({ error: "unauthorized" }, 401, origin);

  if (action === "list") return await handleList(payload, origin);
  if (action === "send") return await handleSend(payload, origin);

  return json({ error: "unknown_action" }, 400, origin);
}

/* ── 엔트리포인트 ─────────────────────────────────────────── */

export async function handleRequest(req: Request): Promise<Response> {
  const origin = req.headers.get("origin");

  if (req.method === "OPTIONS") return emptyResponse(204, origin);

  try {
    if (req.method === "GET") {
      return await handleWatch(req, new URL(req.url), origin);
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

/* ── 테스트 훅 (배포 동작에는 영향 없음) ───────────────────
   · validation/ 의 단위 테스트가 실제 Supabase 없이 핸들러를 검증할 때만 쓴다.
   · AI_OFFICE_PROXY_NO_SERVE=1 이면 리스너를 열지 않는다(테스트 임포트용).
   · 환경변수가 없으면 평소처럼 Deno.serve 로 뜬다. */
let dbOverride: SupabaseClient | null = null;

export function __setDbForTest(client: SupabaseClient | null): void {
  cachedClient = null;
  dbOverride = client;
}

if (Deno.env.get("AI_OFFICE_PROXY_NO_SERVE") !== "1") {
  Deno.serve(handleRequest);
}
