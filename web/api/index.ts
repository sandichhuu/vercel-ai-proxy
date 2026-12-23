// Vercel entry (Bun runtime). Serves the version page and HTTP routes only.
// WebSocket (/ws/app) is NOT supported on Vercel Functions; use `bun run index.ts` on an always-on host.

import { Registry } from "../src/registry";
import { handleHttpRequest } from "../src/httpProxy";
import { versionPage } from "../src/version";

const registry = new Registry();

export default {
  fetch(request: Request): Response | Promise<Response> {
    const { pathname } = new URL(request.url);
    if (pathname === "/ws/app") {
      return new Response("WebSocket is not supported on Vercel", { status: 501 });
    }
    if (request.method === "GET" && (pathname === "/" || pathname === "/version")) {
      return versionPage();
    }
    return handleHttpRequest(request, registry);
  },
};
