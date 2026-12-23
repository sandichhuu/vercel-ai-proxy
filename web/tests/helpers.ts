import { startServer, type RunningServer } from "../src/server";

export const CONNECTION_KEY = "test-connection-key";

export interface Harness {
  base: string;
  wsUrl: string;
  running: RunningServer;
  apps: TestApp[];
  connect: () => TestApp;
  closeAll: () => void;
}

export async function createHarness(): Promise<Harness> {
  const running = startServer({ connectionKey: CONNECTION_KEY, port: 0 });
  const port = running.server.port;
  const base = `http://127.0.0.1:${port}`;
  const wsUrl = `ws://127.0.0.1:${port}/ws/app`;
  const apps: TestApp[] = [];
  return {
    base,
    wsUrl,
    running,
    apps,
    connect() {
      const app = new TestApp(wsUrl);
      apps.push(app);
      return app;
    },
    closeAll() {
      for (const app of apps) app.close();
      running.stop();
    },
  };
}

export function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

export type Frame = { kind: "text"; text: string } | { kind: "binary"; bytes: Uint8Array };

export class TestApp {
  readonly ws: WebSocket;
  frames: Frame[] = [];
  closeCode: number | null = null;
  closeReason = "";
  private closedPromise: Promise<void>;
  private openedPromise: Promise<void>;

  constructor(url: string) {
    this.ws = new WebSocket(url);
    this.ws.binaryType = "arraybuffer";
    this.openedPromise = new Promise<void>((resolve, reject) => {
      this.ws.addEventListener("open", () => resolve(), { once: true });
      this.ws.addEventListener("error", () => reject(new Error("websocket error")), { once: true });
    });
    this.closedPromise = new Promise<void>((resolve) => {
      this.ws.addEventListener("close", (ev) => {
        this.closeCode = ev.code;
        this.closeReason = ev.reason;
        resolve();
      });
    });
    this.ws.addEventListener("message", (ev) => {
      if (typeof ev.data === "string") this.frames.push({ kind: "text", text: ev.data });
      else this.frames.push({ kind: "binary", bytes: new Uint8Array(ev.data as ArrayBuffer) });
    });
  }

  async open(): Promise<void> {
    await this.openedPromise;
  }

  send(obj: unknown): void {
    this.ws.send(JSON.stringify(obj));
  }

  sendBinary(bytes: Uint8Array): void {
    this.ws.send(bytes);
  }

  close(): void {
    try {
      this.ws.close();
    } catch {
      /* ignore */
    }
  }

  get isOpen(): boolean {
    return this.ws.readyState === WebSocket.OPEN;
  }

  async waitClosed(ms = 3000): Promise<void> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<void>((_, rej) => {
      timer = setTimeout(() => rej(new Error("close timeout")), ms);
    });
    try {
      await Promise.race([this.closedPromise, timeout]);
    } finally {
      if (timer) clearTimeout(timer);
    }
  }

  private takeText(pred: (m: Record<string, unknown>) => boolean): Record<string, unknown> | null {
    const idx = this.frames.findIndex((f) => f.kind === "text" && pred(parseJson(f.text)));
    if (idx < 0) return null;
    const f = this.frames[idx] as { kind: "text"; text: string };
    this.frames.splice(idx, 1);
    return parseJson(f.text);
  }

  async waitForText(
    pred: (m: Record<string, unknown>) => boolean,
    ms = 3000,
  ): Promise<Record<string, unknown>> {
    const start = Date.now();
    while (Date.now() - start < ms) {
      const found = this.takeText(pred);
      if (found !== null) return found;
      await sleep(15);
    }
    throw new Error("timeout waiting for text message");
  }

  async waitForBinary(ms = 3000): Promise<Uint8Array> {
    const start = Date.now();
    while (Date.now() - start < ms) {
      const idx = this.frames.findIndex((f) => f.kind === "binary");
      if (idx >= 0) {
        const f = this.frames[idx] as { kind: "binary"; bytes: Uint8Array };
        this.frames.splice(idx, 1);
        return f.bytes;
      }
      await sleep(15);
    }
    throw new Error("timeout waiting for binary frame");
  }

  hasText(pred: (m: Record<string, unknown>) => boolean): boolean {
    return this.frames.some((f) => f.kind === "text" && pred(parseJson(f.text)));
  }

  drainBinary(): Uint8Array[] {
    const out: Uint8Array[] = [];
    this.frames = this.frames.filter((f) => {
      if (f.kind === "binary") {
        out.push(f.bytes);
        return false;
      }
      return true;
    });
    return out;
  }
}

function parseJson(text: string): Record<string, unknown> {
  try {
    return JSON.parse(text) as Record<string, unknown>;
  } catch {
    return {};
  }
}
