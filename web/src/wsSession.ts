// WebSocket session lifecycle: registration, heartbeat, message dispatch, cleanup.

import { timingSafeEqual, createHash } from "node:crypto";
import {
  PROTOCOL,
  CLOSE_CODES,
  encodeMessage,
  parseControlMessage,
  decodeBinaryFrame,
  validateHeaderPairs,
  idToHex,
  type RegisteredMessage,
} from "./protocol.js";
import { type Registry, hashToken, tokenFingerprint } from "./registry.js";
import { PendingRequest, failAllPendingForSession } from "./pendingRequests.js";
import { log } from "./log.js";

/** Minimal socket surface used here; satisfied by Bun's ServerWebSocket and by the Node `ws` adapter. */
export interface WsLike<T> {
  data: T;
  send(data: string | Uint8Array): unknown;
  close(code?: number, reason?: string): void;
}

export interface WsData {
  session: AppSession | null;
}

export class AppSession {
  readonly ws: WsLike<WsData>;
  state: "awaiting_registration" | "ready" | "closed" = "awaiting_registration";
  tokenHash = "";
  tokenFingerprint = "";
  lastSeen = Date.now();
  readonly pending = new Map<string, PendingRequest>();
  registrationTimer: ReturnType<typeof setTimeout> | null = null;

  constructor(ws: WsLike<WsData>) {
    this.ws = ws;
  }
}

function constantTimeEqual(a: string, b: string): boolean {
  const ha = createHash("sha256").update(a, "utf8").digest();
  const hb = createHash("sha256").update(b, "utf8").digest();
  return ha.length === hb.length && timingSafeEqual(ha, hb);
}

function isValidRequestToken(token: unknown): token is string {
  if (typeof token !== "string") return false;
  const bytes = new TextEncoder().encode(token).length;
  if (bytes === 0 || bytes > 512) return false;
  if (/[\x00-\x1f\x7f]/.test(token)) return false;
  if (/\s/.test(token)) return false;
  return true;
}

function isValidStatusText(s: unknown): s is string {
  return typeof s === "string" && !/[\r\n\0]/.test(s);
}

export interface WsHandlers {
  open(ws: WsLike<WsData>): void;
  message(ws: WsLike<WsData>, data: string | Buffer): void;
  close(ws: WsLike<WsData>, code: number, reason: string): void;
  heartbeat(registry: Registry): void;
}

export function createWsHandlers(registry: Registry, connectionKey: string): WsHandlers {
  function closeSession(ws: WsLike<WsData>, code: number, reason: string): void {
    try {
      ws.close(code, reason);
    } catch {
      /* already closing */
    }
  }

  function handleRegistration(ws: WsLike<WsData>, session: AppSession, data: string | Buffer): void {
    if (typeof data !== "string") {
      closeSession(ws, CLOSE_CODES.BAD_MESSAGE, "expected text register");
      return;
    }
    const parsed = parseControlMessage(data);
    if (!parsed.ok || parsed.value === undefined || parsed.value.type !== "register") {
      closeSession(ws, CLOSE_CODES.BAD_MESSAGE, "invalid registration");
      return;
    }
    const msg = parsed.value;
    if (msg.protocol !== PROTOCOL.PROTOCOL_VERSION) {
      closeSession(ws, CLOSE_CODES.BAD_MESSAGE, "unsupported protocol");
      return;
    }
    if (typeof msg.connectionKey !== "string" || !constantTimeEqual(msg.connectionKey, connectionKey)) {
      log.warn("registration_bad_key", {});
      closeSession(ws, CLOSE_CODES.BAD_KEY, "invalid connection key");
      return;
    }
    if (!isValidRequestToken(msg.requestToken)) {
      closeSession(ws, CLOSE_CODES.BAD_MESSAGE, "invalid request token");
      return;
    }
    const tokenHash = hashToken(msg.requestToken);
    if (registry.findByTokenHash(tokenHash) !== undefined) {
      log.warn("registration_duplicate_token", { fp: tokenFingerprint(msg.requestToken) });
      closeSession(ws, CLOSE_CODES.DUPLICATE_TOKEN, "request token already registered");
      return;
    }
    session.tokenHash = tokenHash;
    session.tokenFingerprint = tokenFingerprint(msg.requestToken);
    if (!registry.register(tokenHash, session)) {
      closeSession(ws, CLOSE_CODES.DUPLICATE_TOKEN, "request token already registered");
      return;
    }
    session.state = "ready";
    if (session.registrationTimer !== null) {
      clearTimeout(session.registrationTimer);
      session.registrationTimer = null;
    }
    const reg: RegisteredMessage = { type: "registered", protocol: PROTOCOL.PROTOCOL_VERSION };
    ws.send(encodeMessage(reg));
    log.info("app_registered", { fp: session.tokenFingerprint });
  }

  function handleResponseStart(session: AppSession, msg: Record<string, unknown>): void {
    const id = msg.id;
    if (idToHex_check(id) === null) {
      closeSession(session.ws, CLOSE_CODES.BAD_MESSAGE, "invalid response id");
      return;
    }
    const pending = session.pending.get(id as string);
    if (pending === undefined) return; // late frame for a completed request
    const status = msg.status;
    if (typeof status !== "number" || !Number.isInteger(status) || status < 200 || status > 599) {
      closeSession(session.ws, CLOSE_CODES.BAD_MESSAGE, "invalid response status");
      return;
    }
    if (!isValidStatusText(msg.statusText)) {
      closeSession(session.ws, CLOSE_CODES.BAD_MESSAGE, "invalid status text");
      return;
    }
    const hv = validateHeaderPairs(msg.headers);
    if (!hv.ok || hv.value === undefined) {
      closeSession(session.ws, CLOSE_CODES.BAD_MESSAGE, "invalid response headers");
      return;
    }
    pending.onResponseStart({ status, statusText: msg.statusText, headers: hv.value });
  }

  function handleResponseEnd(session: AppSession, msg: Record<string, unknown>): void {
    if (idToHex_check(msg.id) === null) return;
    const pending = session.pending.get(msg.id as string);
    if (pending === undefined) return;
    pending.onResponseEnd();
  }

  function handleResponseError(session: AppSession, msg: Record<string, unknown>): void {
    if (idToHex_check(msg.id) === null) return;
    const pending = session.pending.get(msg.id as string);
    if (pending === undefined) return;
    const status = typeof msg.status === "number" ? msg.status : 502;
    const code = typeof msg.code === "string" ? msg.code : "upstream_error";
    const message = typeof msg.message === "string" ? msg.message : "Upstream error";
    pending.onResponseError(status, code, message);
  }

  function handleControl(session: AppSession, data: string): void {
    const parsed = parseControlMessage(data);
    if (!parsed.ok || parsed.value === undefined) {
      closeSession(session.ws, CLOSE_CODES.BAD_MESSAGE, "invalid message");
      return;
    }
    const msg = parsed.value;
    switch (msg.type) {
      case "pong":
        return;
      case "response_start":
        handleResponseStart(session, msg);
        return;
      case "response_end":
        handleResponseEnd(session, msg);
        return;
      case "response_error":
        handleResponseError(session, msg);
        return;
      default:
        closeSession(session.ws, CLOSE_CODES.BAD_MESSAGE, "unknown message type");
    }
  }

  function handleBinary(session: AppSession, data: Buffer | Uint8Array): void {
    const bytes = data instanceof Uint8Array ? data : new Uint8Array(0);
    const frame = decodeBinaryFrame(bytes);
    if (frame === null) {
      closeSession(session.ws, CLOSE_CODES.BAD_MESSAGE, "invalid binary frame");
      return;
    }
    const id = idToHex(frame.id);
    const pending = session.pending.get(id);
    if (pending === undefined) return; // late frame after cancel/disconnect: ignore
    pending.onResponseBody(frame.payload);
  }

  return {
    open(ws: WsLike<WsData>): void {
      const session = new AppSession(ws);
      ws.data.session = session;
      session.registrationTimer = setTimeout(() => {
        if (session.state === "awaiting_registration") {
          log.warn("registration_timeout", {});
          closeSession(ws, CLOSE_CODES.BAD_MESSAGE, "registration timeout");
        }
      }, PROTOCOL.REGISTRATION_TIMEOUT_MS);
    },

    message(ws: WsLike<WsData>, data: string | Buffer): void {
      const session = ws.data.session;
      if (session === null) {
        closeSession(ws, CLOSE_CODES.BAD_MESSAGE, "no session");
        return;
      }
      if (session.state === "closed") return;
      session.lastSeen = Date.now();
      try {
        if (session.state === "awaiting_registration") {
          handleRegistration(ws, session, data);
          return;
        }
        if (typeof data === "string") {
          handleControl(session, data);
        } else {
          handleBinary(session, data);
        }
      } catch (e) {
        log.error("ws_message_error", { message: (e as Error).message });
        closeSession(ws, CLOSE_CODES.BAD_MESSAGE, "internal error");
      }
    },

    close(ws: WsLike<WsData>, code: number, reason: string): void {
      const session = ws.data.session;
      if (session === null || session.state === "closed") return;
      session.state = "closed";
      if (session.registrationTimer !== null) {
        clearTimeout(session.registrationTimer);
        session.registrationTimer = null;
      }
      registry.unregister(session);
      failAllPendingForSession(session);
      log.info("app_disconnected", { fp: session.tokenFingerprint, code, reason });
    },

    heartbeat(reg: Registry): void {
      const now = Date.now();
      for (const session of reg.all()) {
        if (session.state !== "ready") continue;
        if (now - session.lastSeen > PROTOCOL.HEARTBEAT_TIMEOUT_MS) {
          log.warn("heartbeat_timeout", { fp: session.tokenFingerprint });
          closeSession(session.ws, CLOSE_CODES.GOING_AWAY, "heartbeat timeout");
          continue;
        }
        try {
          session.ws.send(encodeMessage({ type: "ping" }));
        } catch {
          /* socket may be closing */
        }
      }
    },
  };
}

/** Validate a 32-lowercase-hex request id; returns the id or null. */
function idToHex_check(id: unknown): string | null {
  if (typeof id !== "string" || !/^[0-9a-f]{32}$/.test(id)) return null;
  return id;
}
