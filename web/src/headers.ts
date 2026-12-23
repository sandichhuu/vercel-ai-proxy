// Bearer parsing, hop-by-hop header filtering, and header validation.

import type { HeaderPair } from "./protocol.js";

const HOP_BY_HOP = new Set([
  "connection",
  "keep-alive",
  "proxy-authenticate",
  "proxy-authorization",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
]);

export interface BearerResult {
  ok: boolean;
  token?: string;
  error?: string;
}

/**
 * Return all values for a header name. Header runtimes combine repeated
 * non-set-cookie headers into a single comma-separated value, so this returns
 * at most one entry for most names.
 */
export function getAllHeader(headers: Headers, name: string): string[] {
  const want = name.toLowerCase();
  const out: string[] = [];
  headers.forEach((value, key) => {
    if (key.toLowerCase() === want) out.push(value);
  });
  return out;
}

/**
 * Parse `Authorization: Bearer <token>`.
 * Requires exactly one authorization header with a valid bearer credential.
 */
export function parseBearer(headers: Headers): BearerResult {
  const values = getAllHeader(headers, "authorization");
  if (values.length === 0) return { ok: false, error: "missing authorization header" };
  if (values.length > 1) return { ok: false, error: "multiple authorization headers" };
  const raw = (values[0] ?? "").trim();
  const sp = raw.search(/[ \t]/);
  if (sp <= 0) return { ok: false, error: "malformed authorization header" };
  const scheme = raw.slice(0, sp);
  if (scheme.toLowerCase() !== "bearer") return { ok: false, error: "unsupported authorization scheme" };
  const token = raw.slice(sp + 1).trim();
  if (token.length === 0) return { ok: false, error: "empty bearer token" };
  if (/\s/.test(token)) return { ok: false, error: "bearer token contains whitespace" };
  return { ok: true, token };
}

function connectionTokens(headers: Headers): Set<string> {
  const tokens = new Set<string>();
  for (const value of getAllHeader(headers, "connection")) {
    for (const t of value.split(",")) {
      const trimmed = t.trim().toLowerCase();
      if (trimmed.length > 0) tokens.add(trimmed);
    }
  }
  return tokens;
}

/**
 * Build the request headers to forward to the app: drop hop-by-hop headers,
 * any header named in `Connection`, plus `host` and `content-length`.
 */
export function filterRequestHeaders(headers: Headers): HeaderPair[] {
  const connTokens = connectionTokens(headers);
  const out: HeaderPair[] = [];
  headers.forEach((value, name) => {
    const lower = name.toLowerCase();
    if (lower === "host" || lower === "content-length") return;
    if (HOP_BY_HOP.has(lower) || connTokens.has(lower)) return;
    out.push([lower, value]);
  });
  return out;
}

/**
 * Filter response header pairs from the app before exposing them to the client:
 * drop hop-by-hop headers, header names listed in `Connection`, and stale
 * `content-length`/`transfer-encoding` (the response stream sets framing).
 * Repeated headers such as `set-cookie` are preserved.
 */
export function filterResponseHeaders(pairs: HeaderPair[]): Headers {
  const connTokens = new Set<string>();
  for (const [name, value] of pairs) {
    if (name.toLowerCase() === "connection") {
      for (const t of value.split(",")) {
        const trimmed = t.trim().toLowerCase();
        if (trimmed.length > 0) connTokens.add(trimmed);
      }
    }
  }
  const out = new Headers();
  for (const [name, value] of pairs) {
    const lower = name.toLowerCase();
    if (lower === "content-length" || lower === "transfer-encoding") continue;
    if (HOP_BY_HOP.has(lower) || connTokens.has(lower)) continue;
    out.append(name, value);
  }
  return out;
}
