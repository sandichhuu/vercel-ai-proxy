// Shared WebSocket protocol: constants, message types, validation, IDs, binary frames.
// This module is mirrored by app/source/protocol.d. Keep values in sync.

export const PROTOCOL = {
  PROTOCOL_VERSION: 1,
  WS_PATH: "/ws/app",
  REGISTRATION_TIMEOUT_MS: 5000,
  HEARTBEAT_INTERVAL_MS: 20000,
  HEARTBEAT_TIMEOUT_MS: 60000,
  MAX_CONTROL_MESSAGE_BYTES: 262144, // 256 KiB
  MAX_BINARY_PAYLOAD_BYTES: 65536, // 64 KiB, excluding the 16-byte ID prefix
  MAX_REQUEST_BODY_BYTES: 33554432, // 32 MiB
  MAX_HEADER_COUNT: 128,
  MAX_HEADER_BYTES: 65536,
  RESPONSE_HEADER_TIMEOUT_MS: 120000,
  MAX_PENDING_REQUESTS_PER_APP: 64,
  MAX_STREAM_BUFFER_BYTES_PER_REQUEST: 4194304, // 4 MiB
  MAX_OUTBOUND_WS_QUEUE_BYTES: 4194304, // 4 MiB
  REQUEST_ID_BYTES: 16,
  REQUEST_ID_HEX_CHARS: 32,
} as const;

// WebSocket private close codes.
export const CLOSE_CODES = {
  NORMAL: 1000,
  GOING_AWAY: 1001,
  BAD_MESSAGE: 4400, // malformed message / unsupported protocol / invalid registration
  BAD_KEY: 4401, // missing or incorrect CONNECTION_KEY
  DUPLICATE_TOKEN: 4409, // requestToken already registered
} as const;

export type HeaderPair = [string, string];

// ---------- Messages: web -> app ----------

export interface PingMessage {
  type: "ping";
}

export interface RequestStartMessage {
  type: "request_start";
  id: string;
  method: string;
  path: string;
  query: string;
  headers: HeaderPair[];
  bodyLength: number;
}

export interface RequestEndMessage {
  type: "request_end";
  id: string;
}

export interface CancelMessage {
  type: "cancel";
  id: string;
}

export type WebToAppMessage = PingMessage | RequestStartMessage | RequestEndMessage | CancelMessage;

// ---------- Messages: app -> web ----------

export interface RegisterMessage {
  type: "register";
  protocol: number;
  connectionKey: string;
  requestToken: string;
}

export interface RegisteredMessage {
  type: "registered";
  protocol: number;
}

export interface PongMessage {
  type: "pong";
}

export interface ResponseStartMessage {
  type: "response_start";
  id: string;
  status: number;
  statusText: string;
  headers: HeaderPair[];
}

export interface ResponseEndMessage {
  type: "response_end";
  id: string;
  canceled?: boolean;
}

export interface ResponseErrorMessage {
  type: "response_error";
  id: string;
  status: number;
  code: string;
  message: string;
}

export type AppToWebMessage =
  | RegisterMessage
  | PongMessage
  | ResponseStartMessage
  | ResponseEndMessage
  | ResponseErrorMessage;

// ---------- Serialization helpers ----------

export function encodeMessage(msg: WebToAppMessage | RegisteredMessage): string {
  return JSON.stringify(msg);
}

// ---------- Request IDs ----------

export function generateRequestId(): Uint8Array {
  const id = new Uint8Array(PROTOCOL.REQUEST_ID_BYTES);
  crypto.getRandomValues(id);
  return id;
}

export function idToHex(id: Uint8Array): string {
  let out = "";
  for (let i = 0; i < id.length; i++) {
    out += id[i]!.toString(16).padStart(2, "0");
  }
  return out;
}

const HEX_RE = /^[0-9a-f]{32}$/;

export function isValidHexId(s: unknown): s is string {
  return typeof s === "string" && HEX_RE.test(s);
}

export function hexToId(hex: string): Uint8Array | null {
  if (!isValidHexId(hex)) return null;
  const out = new Uint8Array(PROTOCOL.REQUEST_ID_BYTES);
  for (let i = 0; i < PROTOCOL.REQUEST_ID_BYTES; i++) {
    out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

// ---------- Binary frames ----------

/** Encode a binary frame: 16-byte request ID followed by payload bytes. */
export function encodeBinaryFrame(id: Uint8Array, payload: Uint8Array): Uint8Array {
  const out = new Uint8Array(PROTOCOL.REQUEST_ID_BYTES + payload.length);
  out.set(id, 0);
  out.set(payload, PROTOCOL.REQUEST_ID_BYTES);
  return out;
}

/**
 * Decode a binary frame from the wire. Returns null if the frame is too short
 * (missing the ID prefix) or if the payload exceeds the protocol limit.
 */
export function decodeBinaryFrame(data: Uint8Array): { id: Uint8Array; payload: Uint8Array } | null {
  if (data.length < PROTOCOL.REQUEST_ID_BYTES) return null;
  const id = data.slice(0, PROTOCOL.REQUEST_ID_BYTES);
  const payload = data.slice(PROTOCOL.REQUEST_ID_BYTES);
  if (payload.length > PROTOCOL.MAX_BINARY_PAYLOAD_BYTES) return null;
  return { id, payload };
}

// ---------- JSON parsing / validation ----------

export interface ParseResult<T> {
  ok: boolean;
  value?: T;
  error?: string;
}

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

/**
 * Parse an incoming control text message.
 * Returns the parsed object or an error string. Enforces the control size limit.
 */
export function parseControlMessage(data: string | Uint8Array): ParseResult<Record<string, unknown>> {
  const byteLen = typeof data === "string" ? new TextEncoder().encode(data).length : data.length;
  if (byteLen > PROTOCOL.MAX_CONTROL_MESSAGE_BYTES) {
    return { ok: false, error: "control message too large" };
  }
  let text: string;
  try {
    text = typeof data === "string" ? data : new TextDecoder("utf-8", { fatal: true }).decode(data);
  } catch {
    return { ok: false, error: "invalid utf-8" };
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    return { ok: false, error: "invalid json" };
  }
  if (!isPlainObject(parsed)) return { ok: false, error: "message must be a JSON object" };
  return { ok: true, value: parsed };
}

/** Validate a header pair array from the wire. */
export function validateHeaderPairs(headers: unknown): ParseResult<HeaderPair[]> {
  if (!Array.isArray(headers)) return { ok: false, error: "headers must be an array" };
  if (headers.length > PROTOCOL.MAX_HEADER_COUNT) return { ok: false, error: "too many headers" };
  const out: HeaderPair[] = [];
  let total = 0;
  for (const pair of headers) {
    if (!Array.isArray(pair) || pair.length !== 2) return { ok: false, error: "header pair must be [name, value]" };
    const name = pair[0];
    const value = pair[1];
    if (typeof name !== "string" || typeof value !== "string") {
      return { ok: false, error: "header name/value must be strings" };
    }
    if (name.length === 0) return { ok: false, error: "empty header name" };
    if (/[\r\n\0]/.test(name) || /[\r\n\0]/.test(value)) {
      return { ok: false, error: "header contains forbidden control characters" };
    }
    total += name.length + value.length;
    if (total > PROTOCOL.MAX_HEADER_BYTES) return { ok: false, error: "headers too large" };
    out.push([name, value]);
  }
  return { ok: true, value: out };
}
