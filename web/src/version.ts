// Build/commit version shown on the status page.
// Sources, in order: COMMIT_SHA env, common platform env vars, `git rev-parse HEAD`.

const ENV_KEYS = [
  "COMMIT_SHA",
  "VERCEL_GIT_COMMIT_SHA",
  "RAILWAY_GIT_COMMIT_SHA",
  "RENDER_GIT_COMMIT",
  "SOURCE_COMMIT",
  "GITHUB_SHA",
];

export function resolveVersion(env: Record<string, string | undefined> = process.env): string {
  for (const key of ENV_KEYS) {
    const v = env[key]?.trim();
    if (v) return v;
  }
  try {
    const out = Bun.spawnSync(["git", "rev-parse", "HEAD"], { cwd: import.meta.dir });
    if (out.exitCode === 0) {
      const sha = out.stdout.toString().trim();
      if (sha) return sha;
    }
  } catch {
    /* git not available */
  }
  return "unknown";
}

export const VERSION = resolveVersion();

export function versionPage(version: string = VERSION): Response {
  const short = version === "unknown" ? version : version.slice(0, 7);
  const html = `<!doctype html><html><head><meta charset="utf-8"><title>vercel-ai-proxy</title></head>
<body style="font-family:system-ui,sans-serif;margin:2rem"><h1>vercel-ai-proxy</h1>
<p>Version (commit): <code title="${version}">${short}</code></p><p>Full: <code>${version}</code></p></body></html>`;
  return new Response(html, {
    headers: { "content-type": "text/html; charset=utf-8", "cache-control": "no-store", "x-version": version },
  });
}
