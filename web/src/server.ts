// Bun.serve wiring: WebSocket upgrade at /ws/app, HTTP proxy for everything else.

import type { Server } from "bun";
import { PROTOCOL } from "./protocol.js";
import { type WebConfig } from "./config.js";
import { Registry } from "./registry.js";
import { createWsHandlers, type WsData } from "./wsSession.js";
import { handleHttpRequest } from "./httpProxy.js";
import { log } from "./log.js";
import { versionPage } from "./version.js";

export interface RunningServer {
  server: Server<WsData>;
  registry: Registry;
  stop: () => void;
}

export function startServer(config: WebConfig): RunningServer {
  const registry = new Registry();
  const handlers = createWsHandlers(registry, config.connectionKey);

  const maxPayload = Math.max(
    PROTOCOL.MAX_BINARY_PAYLOAD_BYTES + PROTOCOL.REQUEST_ID_BYTES,
    PROTOCOL.MAX_CONTROL_MESSAGE_BYTES,
  );

  const server = Bun.serve<WsData>({
    port: config.port,
    hostname: "0.0.0.0",
    fetch(request, srv) {
      let pathname: string;
      try {
        pathname = new URL(request.url).pathname;
      } catch {
        return new Response("Bad Request", { status: 400 });
      }
      if (pathname === PROTOCOL.WS_PATH) {
        const upgraded = srv.upgrade(request, { data: { session: null } });
        if (upgraded) return undefined;
        return new Response("Upgrade Required", {
          status: 426,
          headers: { "content-type": "text/plain; charset=utf-8" },
        });
      }
      if (request.method === "GET" && (pathname === "/" || pathname === "/version")) {
        return versionPage();
      }
      return handleHttpRequest(request, registry);
    },
    websocket: {
      perMessageDeflate: false,
      maxPayloadLength: maxPayload,
      open(ws) {
        handlers.open(ws);
      },
      message(ws, message) {
        handlers.message(ws, message as string | Buffer);
      },
      close(ws, code, reason) {
        handlers.close(ws, code, reason);
      },
    },
    error(error) {
      log.error("server_error", { message: error instanceof Error ? error.message : String(error) });
      return new Response("Internal Server Error", { status: 500 });
    },
  });

  const heartbeatTimer = setInterval(() => {
    handlers.heartbeat(registry);
  }, PROTOCOL.HEARTBEAT_INTERVAL_MS);

  let stopped = false;
  const stop = (): void => {
    if (stopped) return;
    stopped = true;
    clearInterval(heartbeatTimer);
    for (const session of registry.all()) {
      try {
        session.ws.close(1001, "server shutting down");
      } catch {
        /* ignore */
      }
    }
    try {
      server.stop(true);
    } catch {
      /* ignore */
    }
  };

  return { server, registry, stop };
}
