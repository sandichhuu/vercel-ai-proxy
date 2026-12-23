// Environment loading and validation for the web project.

export interface WebConfig {
  connectionKey: string;
  port: number;
}

const DEFAULT_PORT = 3000;

/**
 * Load and validate web configuration from the environment.
 * Fails (throws) if CONNECTION_KEY is missing or empty.
 * Never logs the key.
 */
export function loadConfig(env: Record<string, string | undefined> = process.env): WebConfig {
  const connectionKey = env.CONNECTION_KEY;
  if (connectionKey === undefined || connectionKey.length === 0) {
    throw new Error("CONNECTION_KEY environment variable is required and must be non-empty");
  }

  let port = DEFAULT_PORT;
  const portRaw = env.PORT;
  if (portRaw !== undefined && portRaw !== "") {
    const parsed = Number(portRaw);
    if (!Number.isInteger(parsed) || parsed <= 0 || parsed > 65535) {
      throw new Error(`Invalid PORT value: ${JSON.stringify(portRaw)}`);
    }
    port = parsed;
  }

  return { connectionKey, port };
}
