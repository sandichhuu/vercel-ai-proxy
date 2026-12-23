import { test, expect, describe } from "bun:test";
import { parseBearer, filterRequestHeaders, filterResponseHeaders } from "../src/headers";

function headers(init: Record<string, string | string[]>): Headers {
  const h = new Headers();
  for (const [k, v] of Object.entries(init)) {
    if (Array.isArray(v)) for (const item of v) h.append(k, item);
    else h.set(k, v);
  }
  return h;
}

describe("parseBearer", () => {
  test("valid token", () => {
    const r = parseBearer(headers({ authorization: "Bearer abc123" }));
    expect(r.ok).toBe(true);
    expect(r.token).toBe("abc123");
  });

  test("lowercase bearer and extra spaces", () => {
    const r = parseBearer(headers({ authorization: "bearer    tok" }));
    expect(r.ok).toBe(true);
    expect(r.token).toBe("tok");
  });

  test("missing header", () => {
    expect(parseBearer(headers({})).ok).toBe(false);
  });

  test("wrong scheme", () => {
    expect(parseBearer(headers({ authorization: "Basic abc" })).ok).toBe(false);
  });

  test("empty token", () => {
    expect(parseBearer(headers({ authorization: "Bearer " })).ok).toBe(false);
  });

  test("multiple authorization headers rejected", () => {
    const h = new Headers();
    h.append("authorization", "Bearer a");
    h.append("authorization", "Bearer b");
    expect(parseBearer(h).ok).toBe(false);
  });
});

describe("filterRequestHeaders", () => {
  test("removes hop-by-hop, host, content-length", () => {
    const h = headers({
      authorization: "Bearer x",
      "content-type": "application/json",
      "x-api-key": "k",
      host: "example.com",
      "content-length": "10",
      connection: "keep-alive",
      "keep-alive": "timeout=5",
      "transfer-encoding": "chunked",
    });
    const pairs = filterRequestHeaders(h);
    const names = pairs.map(([n]) => n);
    expect(names).toContain("authorization");
    expect(names).toContain("content-type");
    expect(names).toContain("x-api-key");
    expect(names).not.toContain("host");
    expect(names).not.toContain("content-length");
    expect(names).not.toContain("connection");
    expect(names).not.toContain("keep-alive");
    expect(names).not.toContain("transfer-encoding");
  });

  test("drops headers named in Connection", () => {
    const h = headers({ connection: "x-custom", "x-custom": "v", "x-keep": "y" });
    const names = filterRequestHeaders(h).map(([n]) => n);
    expect(names).not.toContain("x-custom");
    expect(names).toContain("x-keep");
  });
});

describe("filterResponseHeaders", () => {
  test("strips framing headers and keeps content-type/set-cookie", () => {
    const h = filterResponseHeaders([
      ["content-type", "text/event-stream"],
      ["content-length", "100"],
      ["transfer-encoding", "chunked"],
      ["cache-control", "no-cache"],
      ["set-cookie", "a=1"],
      ["set-cookie", "b=2"],
    ]);
    expect(h.get("content-type")).toBe("text/event-stream");
    expect(h.get("content-length")).toBeNull();
    expect(h.get("transfer-encoding")).toBeNull();
    expect(h.get("cache-control")).toBe("no-cache");
    expect(h.getSetCookie().length).toBe(2);
  });
});
