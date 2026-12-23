// Application entry: load config, start server, handle shutdown signals.

import { loadConfig } from "./config.js";
import { startServer } from "./server.js";
import { log } from "./log.js";

function main(): void {
  let config;
  try {
    config = loadConfig();
  } catch (e) {
    console.error(`Configuration error: ${(e as Error).message}`);
    process.exit(1);
  }

  const { stop } = startServer(config);
  log.info("web_started", { port: config.port });

  const shutdown = (signal: string): void => {
    log.info("shutting_down", { signal });
    stop();
    process.exit(0);
  };

  process.on("SIGINT", () => shutdown("SIGINT"));
  process.on("SIGTERM", () => shutdown("SIGTERM"));
}

main();
