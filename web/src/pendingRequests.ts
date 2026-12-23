// Per-request streaming state: header wait, byte-bounded buffering, timeouts,
// cancellation, cleanup. Owns the ReadableStream controller for a request.

import { PROTOCOL, encodeMessage, type HeaderPair, type CancelMessage } from "./protocol.js";
import type { AppSession } from "./wsSession.js";
import { log } from "./log.js";

export interface ResponseHead {
  status: number;
  statusText: string;
  headers: HeaderPair[];
}

export type HeadResult =
  | { kind: "head"; head: ResponseHead }
  | { kind: "error"; status: number; code: string; message: string }
  | { kind: "timeout" }
  | { kind: "disconnect" };

/** Produce a fresh deferred HeadResult promise. */
function deferred<T>(): {
  promise: Promise<T>;
  resolve: (v: T) => void;
} {
  let resolve!: (v: T) => void;
  const promise = new Promise<T>((res) => {
    resolve = res;
  });
  return { promise, resolve };
}

export class PendingRequest {
  readonly id: string;
  readonly idBytes: Uint8Array;
  readonly session: AppSession;
  readonly method: string;
  readonly headersReady: Promise<HeadResult>;

  private readonly resolveHead: (r: HeadResult) => void;
  private headSettled = false;

  private controller: ReadableStreamDefaultController<Uint8Array> | null = null;
  private buffer: Uint8Array[] = [];
  private bufferedBytes = 0;
  private endReceived = false;
  private finished = false;
  private canceled = false;

  private headerTimer: ReturnType<typeof setTimeout> | null = null;
  private readonly createdAt = Date.now();

  constructor(session: AppSession, id: string, idBytes: Uint8Array, method: string) {
    this.session = session;
    this.id = id;
    this.idBytes = idBytes;
    this.method = method;
    const d = deferred<HeadResult>();
    this.headersReady = d.promise;
    this.resolveHead = d.resolve;

    this.headerTimer = setTimeout(() => {
      if (this.headSettled) return;
      log.warn("response_header_timeout", { id, method });
      this.sendCancel("header_timeout");
      this.settleHead({ kind: "timeout" });
      this.dispose();
    }, PROTOCOL.RESPONSE_HEADER_TIMEOUT_MS);
  }

  private settleHead(result: HeadResult): void {
    if (this.headSettled) return;
    this.headSettled = true;
    if (this.headerTimer !== null) {
      clearTimeout(this.headerTimer);
      this.headerTimer = null;
    }
    this.resolveHead(result);
  }

  // ---------- Called by the WebSocket message dispatcher ----------

  onResponseStart(head: ResponseHead): void {
    if (this.headSettled || this.finished) return;
    this.settleHead({ kind: "head", head });
  }

  onResponseBody(payload: Uint8Array): void {
    if (this.finished || this.canceled) return;
    if (this.method === "HEAD") return; // never forward a body for HEAD
    if (this.controller !== null && this.buffer.length === 0) {
      const ds = this.controller.desiredSize;
      if (ds !== null && ds > 0) {
        try {
          this.controller.enqueue(payload);
          return;
        } catch {
          this.finished = true;
          return;
        }
      }
    }
    this.buffer.push(payload);
    this.bufferedBytes += payload.length;
    if (this.bufferedBytes > PROTOCOL.MAX_STREAM_BUFFER_BYTES_PER_REQUEST) {
      log.warn("stream_buffer_overflow", { id: this.id, bufferedBytes: this.bufferedBytes });
      this.sendCancel("stream_buffer_overflow");
      this.settleHead({ kind: "error", status: 502, code: "stream_buffer_overflow", message: "Client too slow" });
      this.failStream("stream buffer overflow");
      this.dispose();
    }
  }

  onResponseEnd(): void {
    if (this.finished) return;
    this.endReceived = true;
    if (this.buffer.length === 0) this.closeStream();
  }

  onResponseError(status: number, code: string, message: string): void {
    if (this.finished) return;
    if (!this.headSettled) {
      this.settleHead({ kind: "error", status, code, message });
      this.dispose();
      return;
    }
    // Headers already delivered: abort the client stream.
    this.sendCancel("upstream_error");
    this.failStream(message);
    this.dispose();
  }

  onSessionClosed(): void {
    if (!this.headSettled) {
      this.settleHead({ kind: "disconnect" });
    } else if (!this.finished) {
      this.failStream("app disconnected");
    }
    this.dispose();
  }

  // ---------- ReadableStream wiring ----------

  attachController(controller: ReadableStreamDefaultController<Uint8Array>): void {
    this.controller = controller;
    if (this.canceled) {
      try {
        controller.close();
      } catch {
        /* ignore */
      }
      return;
    }
    if (this.finished) {
      // Stream already ended (response_end or error arrived before the controller).
      if (this.endReceived) {
        try {
          controller.close();
        } catch {
          /* ignore */
        }
      } else {
        try {
          controller.error(new Error("stream failed"));
        } catch {
          /* ignore */
        }
      }
      return;
    }
    this.flush();
    if (this.endReceived && this.buffer.length === 0) this.closeStream();
  }

  onPull(): void {
    this.flush();
    if (this.endReceived && this.buffer.length === 0) this.closeStream();
  }

  /** Client aborted (fetch signal). Send cancel upstream and tear down. */
  onClientCancel(): void {
    if (this.finished || this.canceled) return;
    this.canceled = true;
    this.sendCancel("client_disconnect");
    this.finished = true;
    this.buffer = [];
    this.bufferedBytes = 0;
    this.dispose();
  }

  private flush(): void {
    const c = this.controller;
    if (c === null) return;
    while (this.buffer.length > 0) {
      const ds = c.desiredSize;
      if (ds === null || ds <= 0) break;
      const chunk = this.buffer.shift()!;
      this.bufferedBytes -= chunk.length;
      try {
        c.enqueue(chunk);
      } catch {
        this.finished = true;
        return;
      }
    }
  }

  private closeStream(): void {
    if (this.finished) return;
    this.finished = true;
    if (this.controller !== null) {
      try {
        this.controller.close();
      } catch {
        /* already closed */
      }
    }
    this.dispose();
  }

  private failStream(reason: string): void {
    this.finished = true;
    this.buffer = [];
    this.bufferedBytes = 0;
    if (this.controller !== null) {
      try {
        this.controller.error(new Error(reason));
      } catch {
        /* already errored */
      }
    }
  }

  private sendCancel(reason: string): void {
    try {
      const msg: CancelMessage = { type: "cancel", id: this.id };
      this.session.ws.send(encodeMessage(msg));
    } catch {
      /* socket may be gone */
    }
    log.debug("sent_cancel", { id: this.id, reason });
  }

  /** Remove from the session map and clear timers. */
  dispose(): void {
    this.session.pending.delete(this.id);
    if (this.headerTimer !== null) {
      clearTimeout(this.headerTimer);
      this.headerTimer = null;
    }
  }

  ageMs(): number {
    return Date.now() - this.createdAt;
  }
}

/** Fail every pending request owned by a session (called on WebSocket close). */
export function failAllPendingForSession(session: AppSession): void {
  for (const pending of [...session.pending.values()]) {
    pending.onSessionClosed();
  }
  session.pending.clear();
}
