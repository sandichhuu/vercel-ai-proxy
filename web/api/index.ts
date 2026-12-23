// Vercel Function entry (Node.js runtime, Fluid compute): WebSocket at /ws/app plus the HTTP proxy.
// State is in-memory per function instance: HTTP requests only reach apps connected to the SAME instance.

import http from "node:http";
import { Readable } from "node:stream";
import { WebSocketServer, type WebSocket } from "ws";
import { PROTOCOL } from "../src/protocol.js";
import { loadConfig } from "../src/config.js";
import { Registry } from "../src/registry.js";
import { createWsHandlers, type WsData, type WsLike } from "../src/wsSession.js";
import { handleHttpRequest } from "../src/httpProxy.js";
import { versionPage } from "../src/version.js";
import { log } from "../src/log.js";

const config = loadConfig();
const registry = new Registry();
const handlers = createWsHandlers(registry, config.connectionKey);

const maxPayload = Math.max(
  PROTOCOL.MAX_BINARY_PAYLOAD_BYTES + PROTOCOL.REQUEST_ID_BYTES,
  PROTOCOL.MAX_CONTROL_MESSAGE_BYTES,
);

const server = http.createServer();
const wss = new WebSocketServer({ server, maxPayload, perMessageDeflate: false });

wss.on("connection", (raw: WebSocket) => {
  const ws: WsLike<WsData> = {
    data: { session: null },
    send: (d) => raw.send(d),
    close: (code, reason) => raw.close(code, reason),
  };
  handlers.open(ws);
  raw.on("message", (data, isBinary) => {
    const buf = Buffer.isBuffer(data) ? data : Buffer.concat(data as Buffer[]);
    handlers.message(ws, isBinary ? buf : buf.toString("utf8"));
  });
  raw.on("close", (code, reason) => handlers.close(ws, code, reason.toString("utf8")));
  raw.on("error", (e) => log.error("ws_error", { message: e.message }));
});

const heartbeatTimer = setInterval(() => handlers.heartbeat(registry), PROTOCOL.HEARTBEAT_INTERVAL_MS);
heartbeatTimer.unref();

function toFetchRequest(req: http.IncomingMessage, res: http.ServerResponse): Request {
  const headers = new Headers();
  for (const [k, v] of Object.entries(req.headers)) {
    if (v === undefined) continue;
    if (Array.isArray(v)) for (const item of v) headers.append(k, item);
    else headers.set(k, v);
  }
  const abort = new AbortController();
  res.on("close", () => {
    if (!res.writableFinished) abort.abort();
  });
  const method = req.method ?? "GET";
  const hasBody = method !== "GET" && method !== "HEAD";
  const init: RequestInit & { duplex?: "half" } = { method, headers, signal: abort.signal };
  if (hasBody) {
    init.body = Readable.toWeb(req) as unknown as ReadableStream;
    init.duplex = "half";
  }
  return new Request(`https://${req.headers.host ?? "localhost"}${req.url ?? "/"}`, init);
}

async function sendFetchResponse(resp: Response, res: http.ServerResponse): Promise<void> {
  res.statusCode = resp.status;
  resp.headers.forEach((value, key) => res.setHeader(key, value));
  if (resp.body === null) {
    res.end();
    return;
  }
  const reader = resp.body.getReader();
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!res.write(value)) await new Promise<void>((r) => res.once("drain", r));
    }
  } finally {
    res.end();
  }
}

server.on("request", (req, res) => {
  void (async () => {
    try {
      const request = toFetchRequest(req, res);
      const { pathname } = new URL(request.url);
      const resp =
        request.method === "GET" && (pathname === "/" || pathname === "/version")
          ? versionPage()
          : await handleHttpRequest(request, registry);
      await sendFetchResponse(resp, res);
    } catch (e) {
      log.error("http_error", { message: (e as Error).message });
      if (!res.headersSent) {
        res.statusCode = 500;
        res.end("Internal Server Error");
      } else {
        res.destroy();
      }
    }
  })();
});

export default server;
