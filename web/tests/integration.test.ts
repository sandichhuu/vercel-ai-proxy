import { test, expect, describe, beforeEach, afterEach } from "bun:test";
import { createHarness, CONNECTION_KEY, sleep, type Harness } from "./helpers";
import { hexToId, decodeBinaryFrame, PROTOCOL } from "../src/protocol";
import { handleHttpRequest } from "../src/httpProxy";

function frame(idHex: string, payload: Uint8Array): Uint8Array {
  const id = hexToId(idHex);
  if (id === null) throw new Error("bad id");
  const out = new Uint8Array(16 + payload.length);
  out.set(id, 0);
  out.set(payload, 16);
  return out;
}

function enc(s: string): Uint8Array {
  return new TextEncoder().encode(s);
}

function concat(chunks: Uint8Array[]): string {
  const payloads = chunks.map((c) => decodeBinaryFrame(c)!.payload);
  return new TextDecoder().decode(
    payloads.reduce((acc, c) => {
      const merged = new Uint8Array(acc.length + c.length);
      merged.set(acc, 0);
      merged.set(c, acc.length);
      return merged;
    }, new Uint8Array(0)),
  );
}

let h: Harness;

beforeEach(async () => {
  h = await createHarness();
});

afterEach(() => {
  h.closeAll();
});

async function register(app: ReturnType<Harness["connect"]>, token: string): Promise<void> {
  await app.open();
  app.send({ type: "register", protocol: 1, connectionKey: CONNECTION_KEY, requestToken: token });
  await app.waitForText((m) => m.type === "registered");
}

describe("registration", () => {
  test("wrong CONNECTION_KEY closes with 4401", async () => {
    const app = h.connect();
    await app.open();
    app.send({ type: "register", protocol: 1, connectionKey: "wrong-key", requestToken: "tok" });
    await app.waitClosed();
    expect(app.closeCode).toBe(4401);
  });

  test("duplicate REQUEST_TOKEN closes second with 4409, first stays usable", async () => {
    const a = h.connect();
    await register(a, "dup-token");
    const b = h.connect();
    await b.open();
    b.send({ type: "register", protocol: 1, connectionKey: CONNECTION_KEY, requestToken: "dup-token" });
    await b.waitClosed();
    expect(b.closeCode).toBe(4409);
    expect(a.isOpen).toBe(true);
  });
});

describe("routing", () => {
  test("request routes only to matching token; unknown token 401", async () => {
    const a = h.connect();
    const b = h.connect();
    await register(a, "token-a");
    await register(b, "token-b");

    const fetchP = fetch(`${h.base}/v1/chat/completions`, {
      method: "POST",
      headers: { authorization: "Bearer token-a", "content-type": "application/json" },
      body: "{}",
    });
    const start = await a.waitForText((m) => m.type === "request_start");
    const id = start.id as string;
    expect(b.hasText((m) => m.type === "request_start")).toBe(false);

    // finish the request so fetch resolves
    a.send({
      type: "response_start",
      id,
      status: 200,
      statusText: "OK",
      headers: [["content-type", "application/json"]],
    });
    a.send({ type: "response_end", id });
    const res = await fetchP;
    expect(res.status).toBe(200);

    // unknown token
    const res2 = await fetch(`${h.base}/v1/chat/completions`, {
      method: "POST",
      headers: { authorization: "Bearer token-c" },
      body: "{}",
    });
    expect(res2.status).toBe(401);
  });

  test("missing bearer token 401 and no app receives frames", async () => {
    const a = h.connect();
    await register(a, "token-a");
    const res = await fetch(`${h.base}/v1/x`, { method: "POST", body: "{}" });
    expect(res.status).toBe(401);
    await sleep(100);
    expect(a.hasText((m) => m.type === "request_start")).toBe(false);
  });
});

describe("relay", () => {
  test("forwards headers/body and streams response back", async () => {
    const a = h.connect();
    await register(a, "token-a");

    const fetchP = fetch(`${h.base}/v1/chat/completions?foo=1`, {
      method: "POST",
      headers: {
        authorization: "Bearer token-a",
        "content-type": "application/json",
        "x-api-key": "secret-key",
        "anthropic-version": "2023-06-01",
        connection: "keep-alive",
        "x-note": "hello",
      },
      body: JSON.stringify({ model: "x", messages: [] }),
    });

    const start = await a.waitForText((m) => m.type === "request_start");
    const id = start.id as string;
    expect(start.method).toBe("POST");
    expect(start.path).toBe("/v1/chat/completions");
    expect(start.query).toBe("?foo=1");
    const names = (start.headers as [string, string][]).map(([n]) => n);
    expect(names).toContain("authorization");
    expect(names).toContain("x-api-key");
    expect(names).toContain("anthropic-version");
    expect(names).toContain("content-type");
    expect(names).not.toContain("host");
    expect(names).not.toContain("content-length");
    expect(names).not.toContain("connection");
    expect(names).not.toContain("keep-alive");

    const end = await a.waitForText((m) => m.type === "request_end");
    expect(end.id).toBe(id);
    const bodyText = concat(a.drainBinary());
    expect(bodyText).toBe(JSON.stringify({ model: "x", messages: [] }));

    a.send({
      type: "response_start",
      id,
      status: 200,
      statusText: "OK",
      headers: [
        ["content-type", "text/event-stream"],
        ["cache-control", "no-cache"],
        ["transfer-encoding", "chunked"],
      ],
    });
    a.sendBinary(frame(id, enc("data: one\n\n")));
    a.sendBinary(frame(id, enc("data: two\n\n")));
    a.send({ type: "response_end", id });

    const res = await fetchP;
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toBe("text/event-stream");
    expect(res.headers.get("cache-control")).toBe("no-cache");
    expect(await res.text()).toBe("data: one\n\ndata: two\n\n");
  });

  test("streams chunks incrementally before response_end", async () => {
    const a = h.connect();
    await register(a, "token-a");

    const fetchP = fetch(`${h.base}/stream`, {
      method: "POST",
      headers: { authorization: "Bearer token-a" },
      body: "{}",
    });
    const start = await a.waitForText((m) => m.type === "request_start");
    const id = start.id as string;
    await a.waitForText((m) => m.type === "request_end");

    a.send({
      type: "response_start",
      id,
      status: 200,
      statusText: "OK",
      headers: [["content-type", "text/event-stream"]],
    });
    a.sendBinary(frame(id, enc("first")));
    const res = await fetchP;
    expect(res.status).toBe(200);
    const reader = res.body!.getReader();

    const first = await reader.read();
    expect(new TextDecoder().decode(first.value)).toBe("first");

    a.sendBinary(frame(id, enc("second")));
    const second = await reader.read();
    expect(new TextDecoder().decode(second.value)).toBe("second");

    a.send({ type: "response_end", id });
    const done = await reader.read();
    expect(done.done).toBe(true);
  });

  test("app disconnect before response_start yields 502", async () => {
    const a = h.connect();
    await register(a, "token-a");
    const fetchP = fetch(`${h.base}/v1/x`, {
      method: "POST",
      headers: { authorization: "Bearer token-a" },
      body: "{}",
    });
    await a.waitForText((m) => m.type === "request_start");
    a.close();
    const res = await fetchP;
    expect(res.status).toBe(502);
  });

  test("client abort sends cancel to app", async () => {
    const a = h.connect();
    await register(a, "token-a");
    const controller = new AbortController();
    const fetchP = fetch(`${h.base}/v1/x`, {
      method: "POST",
      headers: { authorization: "Bearer token-a" },
      body: "{}",
      signal: controller.signal,
    });
    const start = await a.waitForText((m) => m.type === "request_start");
    const id = start.id as string;
    await a.waitForText((m) => m.type === "request_end");
    a.send({
      type: "response_start",
      id,
      status: 200,
      statusText: "OK",
      headers: [["content-type", "text/event-stream"]],
    });
    a.sendBinary(frame(id, enc("hello")));
    const res = await fetchP; // headers resolved
    const reader = res.body!.getReader();
    await reader.read();
    controller.abort();
    const cancel = await a.waitForText((m) => m.type === "cancel");
    expect(cancel.id).toBe(id);
  });

  test("oversized request body returns 413", async () => {
    const a = h.connect();
    await register(a, "token-a");
    const fake = {
      headers: new Headers({
        authorization: "Bearer token-a",
        "content-length": String(PROTOCOL.MAX_REQUEST_BODY_BYTES + 1),
      }),
      body: null,
      url: `${h.base}/v1/x`,
      method: "POST",
      signal: new AbortController().signal,
    } as unknown as Request;
    const res = await handleHttpRequest(fake, h.running.registry);
    expect(res.status).toBe(413);
  });

  test("response_error maps to safe status", async () => {
    const a = h.connect();
    await register(a, "token-a");
    const fetchP = fetch(`${h.base}/v1/x`, {
      method: "POST",
      headers: { authorization: "Bearer token-a" },
      body: "{}",
    });
    const start = await a.waitForText((m) => m.type === "request_start");
    const id = start.id as string;
    a.send({
      type: "response_error",
      id,
      status: 502,
      code: "upstream_unreachable",
      message: "Could not connect to LOCAL_URL",
    });
    const res = await fetchP;
    expect(res.status).toBe(502);
    const body = (await res.json()) as { error: { code: string } };
    expect(body.error.code).toBe("upstream_unreachable");
  });
});
