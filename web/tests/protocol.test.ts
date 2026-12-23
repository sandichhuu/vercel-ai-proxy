import { test, expect, describe } from "bun:test";
import {
  PROTOCOL,
  generateRequestId,
  idToHex,
  hexToId,
  isValidHexId,
  decodeBinaryFrame,
  encodeBinaryFrame,
  parseControlMessage,
  validateHeaderPairs,
} from "../src/protocol";

describe("request ids", () => {
  test("generated id is 16 bytes / 32 lowercase hex", () => {
    const id = generateRequestId();
    expect(id.length).toBe(16);
    const hex = idToHex(id);
    expect(isValidHexId(hex)).toBe(true);
    const back = hexToId(hex);
    expect(back).not.toBeNull();
    expect(Array.from(back!)).toEqual(Array.from(id));
  });

  test("rejects invalid hex", () => {
    expect(isValidHexId("xyz")).toBe(false);
    expect(isValidHexId("A".repeat(32))).toBe(false);
    expect(hexToId("zz")).toBeNull();
  });
});

describe("binary frames", () => {
  test("round trip", () => {
    const id = generateRequestId();
    const payload = new Uint8Array([1, 2, 3]);
    const frame = encodeBinaryFrame(id, payload);
    const decoded = decodeBinaryFrame(frame);
    expect(decoded).not.toBeNull();
    expect(Array.from(decoded!.id)).toEqual(Array.from(id));
    expect(Array.from(decoded!.payload)).toEqual([1, 2, 3]);
  });

  test("rejects short frame", () => {
    expect(decodeBinaryFrame(new Uint8Array(10))).toBeNull();
  });

  test("rejects oversized payload", () => {
    const id = generateRequestId();
    const payload = new Uint8Array(PROTOCOL.MAX_BINARY_PAYLOAD_BYTES + 1);
    const frame = new Uint8Array(16 + payload.length);
    frame.set(id, 0);
    expect(decodeBinaryFrame(frame)).toBeNull();
  });
});

describe("parseControlMessage", () => {
  test("valid json", () => {
    const r = parseControlMessage('{"type":"pong"}');
    expect(r.ok).toBe(true);
    expect(r.value).toEqual({ type: "pong" });
  });

  test("invalid json", () => {
    expect(parseControlMessage("{not json").ok).toBe(false);
  });

  test("non-object", () => {
    expect(parseControlMessage("[1,2]").ok).toBe(false);
  });

  test("oversized", () => {
    const big = "x".repeat(PROTOCOL.MAX_CONTROL_MESSAGE_BYTES + 10);
    expect(parseControlMessage(big).ok).toBe(false);
  });
});

describe("validateHeaderPairs", () => {
  test("valid pairs", () => {
    const r = validateHeaderPairs([["a", "b"], ["c", "d"]]);
    expect(r.ok).toBe(true);
    expect(r.value).toEqual([["a", "b"], ["c", "d"]]);
  });

  test("rejects CR/LF in value", () => {
    expect(validateHeaderPairs([["a", "b\r\nc"]]).ok).toBe(false);
  });

  test("rejects non-array", () => {
    expect(validateHeaderPairs("nope").ok).toBe(false);
  });

  test("rejects malformed pair", () => {
    expect(validateHeaderPairs([["onlyname"]]).ok).toBe(false);
  });
});
