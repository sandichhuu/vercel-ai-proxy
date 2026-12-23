import { test, expect, describe } from "bun:test";
import { Registry, hashToken, tokenFingerprint } from "../src/registry";
import { AppSession } from "../src/wsSession";

function fakeSession(hash: string): AppSession {
  const ws = { close() {}, send() {} } as unknown as ConstructorParameters<typeof AppSession>[0];
  const s = new AppSession(ws);
  s.tokenHash = hash;
  return s;
}

describe("Registry", () => {
  test("register / find / unregister", () => {
    const reg = new Registry();
    const h = hashToken("token-a");
    const s = fakeSession(h);
    expect(reg.register(h, s)).toBe(true);
    expect(reg.findByTokenHash(h)).toBe(s);
    expect(reg.unregister(s)).toBe(true);
    expect(reg.findByTokenHash(h)).toBeUndefined();
  });

  test("duplicate token rejected", () => {
    const reg = new Registry();
    const h = hashToken("token-a");
    expect(reg.register(h, fakeSession(h))).toBe(true);
    expect(reg.register(h, fakeSession(h))).toBe(false);
  });

  test("stale close does not remove newer session", () => {
    const reg = new Registry();
    const h = hashToken("token-a");
    const older = fakeSession(h);
    const newer = fakeSession(h);
    reg.register(h, older);
    // simulate re-registration by removing then adding newer
    reg.unregister(older);
    reg.register(h, newer);
    // older close tries to unregister again -> must not remove newer
    expect(reg.unregister(older)).toBe(false);
    expect(reg.findByTokenHash(h)).toBe(newer);
  });
});

describe("token hashing", () => {
  test("hash is stable 64 hex and fingerprint short", () => {
    const h = hashToken("secret");
    expect(h).toMatch(/^[0-9a-f]{64}$/);
    expect(tokenFingerprint("secret")).toHaveLength(12);
    expect(tokenFingerprint("secret")).not.toBe("secret");
  });
});
