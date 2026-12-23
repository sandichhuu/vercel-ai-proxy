# vercel-ai-proxy

Call an AI API (OpenAI- or Anthropic-compatible) running on your local machine through a public URL.

```text
Client --HTTPS, Bearer <REQUEST_TOKEN>--> web (Bun) <==WebSocket /ws/app==> app.exe --HTTP--> LOCAL_URL + LOCAL_TOKEN
```

- `web/`: Bun/TypeScript server that accepts public requests and holds WebSocket connections from apps.
- `app/`: D console application (`-betterC`, Windows) that connects to the web server and relays requests to the local API.
- Each app uses its own `REQUEST_TOKEN`. The web server routes a request to the app whose token matches the caller's bearer token.
- Design details: `docs/base_features.md`, `docs/implement_base_features.md`.

## Build

Requirements: Windows, [Bun](https://bun.sh), DMD (D compiler), and MSVC build tools (for linking).

```bat
build.bat
```

Output:

- `release/web/index.js`: web bundle.
- `release/app/app.exe`: the app.

## Deploy the web server

> [!WARNING]
> The web server keeps WebSocket connections and the token registry in process memory, so HTTP requests only reach apps connected to the **same instance**.
> Vercel Functions support WebSockets (Fluid compute), but each connection is pinned to one function instance, closes when the function reaches its maximum duration (the app reconnects automatically), and Vercel may run several instances. Without a shared store (for example Redis) a request that lands on another instance returns "app not connected".
> For reliable behavior, run the web server as an always-on single Bun process (VPS, Railway, Fly.io, Render, etc.) behind HTTPS.

### Environment variables

| Variable | Required | Description |
| --- | --- | --- |
| `CONNECTION_KEY` | Yes | Shared key between web and app. Must match `CONNECTION_KEY` in the app's `config.ini`. The web server will not start without it. |
| `PORT` | No | Listening port, default `3000`. |

Use a long random string for `CONNECTION_KEY`, for example:

```powershell
-join ((48..57)+(97..122) | Get-Random -Count 40 | % {[char]$_})
```

### Deploy steps on Vercel

1. Push the repo to Git and import it into Vercel. Set **Root Directory** to `web`.
2. Add the `CONNECTION_KEY` environment variable (Project Settings → Environment Variables).
3. Make sure **Fluid compute** is enabled. Deploy. The entry point is the Node.js function `web/api/index.ts` (WebSocket via `ws`), routed by `web/vercel.json`. `web/index.ts` is only for running with Bun.
4. Note the public URL, for example `https://your-web-project.vercel.app`. This is the `URL` value for the app.
5. Verify: open `https://your-web-project.vercel.app/` (version page) and `curl https://.../v1/models` without a token should return `401`. Then start the app and check the logs for `app_registered`.

### Run the web server elsewhere (Bun)

Run from source or from the built bundle:

```bat
cd web
set CONNECTION_KEY=your-secret
bun run index.ts
:: or
set CONNECTION_KEY=your-secret
bun release\web\index.js
```

Run the tests with `cd web && bun test`.

## Run the app locally

### First run: create `config.ini`

Run `release\app\app.exe` (double-click or from a terminal). If there is no `config.ini` next to the exe, the app creates a template and exits with code `0`. If the file exists but has missing or invalid values, the app prints the names of the invalid fields (not their values) and exits with a non-zero code.

`config.ini` is always located next to `app.exe`, regardless of the current working directory.

### `config.ini` parameters

| Parameter | Required | Description |
| --- | --- | --- |
| `URL` | Yes | Public address of the web server (`http://` or `https://`). The app converts it to `ws(s)://.../ws/app`. |
| `CONNECTION_KEY` | Yes | Must equal the web server's `CONNECTION_KEY`. Must not contain whitespace. |
| `REQUEST_TOKEN` | Yes | Bearer token identifying this app. **Must be unique among connected apps.** Must not contain whitespace. |
| `LOCAL_URL` | Yes | Address of the local AI API (`http://` or `https://`). |
| `LOCAL_TOKEN` | Yes | Appended directly to `LOCAL_URL`, with no separator inserted. |

The upstream URL is built as `LOCAL_URL + LOCAL_TOKEN + path + query`. For example, `LOCAL_URL=http://127.0.0.1:8080/`, `LOCAL_TOKEN=gateway-token` and a request to `/v1/chat/completions?foo=1` calls `http://127.0.0.1:8080/gateway-token/v1/chat/completions?foo=1`. Add any needed `/` yourself.

Example:

```ini
URL=https://your-web-project.vercel.app
CONNECTION_KEY=replace-with-a-shared-secret
REQUEST_TOKEN=replace-with-a-unique-request-token
LOCAL_URL=http://localhost:8080/
LOCAL_TOKEN=replace-with-local-token
```

Parsing rules: lines starting with `;` or `#` are comments, the key is split at the first `=`, duplicate keys are errors, and unknown keys only produce a warning.

### Run

```bat
release\app\app.exe
```

The app connects over WebSocket, registers, and stays connected. If the connection drops, it retries with exponential backoff (up to 30 seconds). It exits with an error when the server closes the connection with one of these codes: `4401` (wrong `CONNECTION_KEY`), `4409` (`REQUEST_TOKEN` already in use by another app), or `4400` (protocol or registration error).

To run several apps, copy `app.exe` into separate folders, each with its own `config.ini` and a different `REQUEST_TOKEN`.

## Call the API

Use the `REQUEST_TOKEN` as the bearer token:

```bash
curl https://your-web-project.vercel.app/v1/chat/completions \
  -H "Authorization: Bearer <REQUEST_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{"model":"your-model","messages":[{"role":"user","content":"hi"}],"stream":true}'
```

- Only the `Authorization: Bearer` header is used for routing. Anthropic clients must be configured to send a bearer token. An `x-api-key` header is still forwarded unchanged to the local API.
- A missing or wrong token, or an offline app, returns `401`.
- Limits: request body up to 32 MiB, up to 64 concurrent requests per app.

## Security notes

- Use `https://` (that is, `wss://`) for every non-local deployment. TLS certificates are always verified.
- Keys and tokens are never written to logs or error messages.
- Do not commit a `config.ini` containing real values.

## Star History

<a href="https://www.star-history.com/?repos=sandichhuu%2Fvercel-ai-proxy&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=sandichhuu/vercel-ai-proxy&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=sandichhuu/vercel-ai-proxy&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=sandichhuu/vercel-ai-proxy&type=date&legend=top-left" />
 </picture>
</a>
