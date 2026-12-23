// HTTP request admission, routing, relay, and response streaming.

import {
  PROTOCOL,
  generateRequestId,
  idToHex,
  encodeMessage,
  encodeBinaryFrame,
  type RequestStartMessage,
  type RequestEndMessage,
} from "./protocol.js";
import { parseBearer, filterRequestHeaders, filterResponseHeaders } from "./headers.js";
import { type Registry, hashToken } from "./registry.js";
import { Errors, safeErrorStatus, jsonErrorResponse } from "./errors.js";
import { PendingRequest } from "./pendingRequests.js";
import { log } from "./log.js";

const BODY_CHUNK_BYTES = 32 * 1024;
const MAX_BODY = PROTOCOL.MAX_REQUEST_BODY_BYTES;

type BodyResult = { ok: true; body: Uint8Array } | { ok: false; status: number };

async function readBody(request: Request): Promise<BodyResult> {
  const contentLength = request.headers.get("content-length");
  if (contentLength !== null) {
    const n = Number(contentLength);
    if (Number.isFinite(n) && n > MAX_BODY) return { ok: false, status: 413 };
  }
  if (request.body === null) return { ok: true, body: new Uint8Array(0) };

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value === undefined) continue;
      total += value.length;
      if (total > MAX_BODY) {
        try {
          await reader.cancel();
        } catch {
          /* ignore */
        }
        return { ok: false, status: 413 };
      }
      chunks.push(value);
    }
  } catch {
    return { ok: false, status: 400 };
  }

  const body = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    body.set(chunk, offset);
    offset += chunk.length;
  }
  return { ok: true, body };
}

function mapAppError(status: number, code: string, message: string): Response {
  const safe = safeErrorStatus(status);
  const type = safe === 501 || safe >= 500 ? "api_error" : "invalid_request_error";
  return jsonErrorResponse(safe, type, code, message);
}

export async function handleHttpRequest(request: Request, registry: Registry): Promise<Response> {
  const startedAt = Date.now();

  const bearer = parseBearer(request.headers);
  if (!bearer.ok || bearer.token === undefined) {
    return Errors.authentication("invalid_request_token", "Missing or invalid bearer token");
  }

  const session = registry.findByTokenHash(hashToken(bearer.token));
  if (session === undefined || session.state !== "ready") {
    return Errors.authentication("invalid_request_token", "Missing or invalid bearer token");
  }

  const bodyResult = await readBody(request);
  if (!bodyResult.ok) {
    if (bodyResult.status === 413) return Errors.payloadTooLarge();
    return Errors.badRequest("invalid_body", "Could not read request body");
  }
  const body = bodyResult.body;

  if (session.pending.size >= PROTOCOL.MAX_PENDING_REQUESTS_PER_APP) {
    return Errors.overloaded();
  }

  let path: string;
  let query: string;
  try {
    const url = new URL(request.url);
    path = url.pathname;
    query = url.search;
  } catch {
    return Errors.badRequest("invalid_url", "Invalid request URL");
  }
  if (!path.startsWith("/") || /[\x00-\x1f]/.test(path)) {
    return Errors.badRequest("invalid_path", "Invalid request path");
  }

  const idBytes = generateRequestId();
  const id = idToHex(idBytes);
  const method = request.method.toUpperCase();
  const headers = filterRequestHeaders(request.headers);

  const pending = new PendingRequest(session, id, idBytes, method);
  session.pending.set(id, pending);

  try {
    const startMessage: RequestStartMessage = {
      type: "request_start",
      id,
      method,
      path,
      query,
      headers,
      bodyLength: body.length,
    };
    session.ws.send(encodeMessage(startMessage));
    for (let offset = 0; offset < body.length; offset += BODY_CHUNK_BYTES) {
      const chunk = body.subarray(offset, Math.min(offset + BODY_CHUNK_BYTES, body.length));
      session.ws.send(encodeBinaryFrame(idBytes, chunk));
    }
    const endMessage: RequestEndMessage = { type: "request_end", id };
    session.ws.send(encodeMessage(endMessage));
  } catch (e) {
    pending.dispose();
    log.warn("send_request_failed", { id, message: (e as Error).message });
    return Errors.appDisconnected();
  }

  const result = await pending.headersReady;

  if (result.kind === "disconnect") {
    return Errors.appDisconnected();
  }
  if (result.kind === "timeout") {
    return Errors.headerTimeout();
  }
  if (result.kind === "error") {
    return mapAppError(result.status, result.code, result.message);
  }

  const head = result.head;

  // Bodiless responses must not carry a stream body.
  if (method === "HEAD" || head.status === 204 || head.status === 304) {
    return new Response(null, {
      status: head.status,
      statusText: head.statusText,
      headers: filterResponseHeaders(head.headers),
    });
  }

  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      pending.attachController(controller);
    },
    pull() {
      pending.onPull();
    },
    cancel() {
      pending.onClientCancel();
    },
  });

  if (request.signal !== undefined) {
    request.signal.addEventListener("abort", () => pending.onClientCancel(), { once: true });
  }

  log.debug("relay_response_start", {
    id,
    method,
    path,
    status: head.status,
    ms: Date.now() - startedAt,
  });

  return new Response(stream, {
    status: head.status,
    statusText: head.statusText,
    headers: filterResponseHeaders(head.headers),
  });
}
