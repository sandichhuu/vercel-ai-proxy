// Token-hash -> active app session registry (in-memory).

import { createHash } from "node:crypto";
import type { AppSession } from "./wsSession.js";

/** SHA-256 hash of a raw token. Used as the registry map key. */
export function hashToken(token: string): string {
  return createHash("sha256").update(token, "utf8").digest("hex");
}

/** Short, non-reversible fingerprint for logging. Never log the raw token. */
export function tokenFingerprint(token: string): string {
  return hashToken(token).slice(0, 12);
}

export class Registry {
  private readonly byHash = new Map<string, AppSession>();

  /** Register a session unless the token hash is already active. */
  register(tokenHash: string, session: AppSession): boolean {
    if (this.byHash.has(tokenHash)) return false;
    this.byHash.set(tokenHash, session);
    return true;
  }

  findByTokenHash(tokenHash: string): AppSession | undefined {
    return this.byHash.get(tokenHash);
  }

  /** Remove a session only if it is still the current mapping for its token. */
  unregister(session: AppSession): boolean {
    if (this.byHash.get(session.tokenHash) === session) {
      this.byHash.delete(session.tokenHash);
      return true;
    }
    return false;
  }

  size(): number {
    return this.byHash.size;
  }

  all(): AppSession[] {
    return [...this.byHash.values()];
  }
}
