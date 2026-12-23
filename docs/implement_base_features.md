# Implementation Guide: Base Features

## Purpose

This document describes how to implement the features defined in `docs/base_features.md`. It covers the shared WebSocket protocol, the Bun web modules, the D console app modules, configuration lifecycle, build automation, testing, and deployment constraints.

The implementation is split into two projects:

- `web/` — Bun/TypeScript server that accepts public API requests and holds WebSocket connections from app instances.
- `app/` — D console application compiled with `betterC` that connects to the web project and relays requests to a local or remote AI API.

## Architecture Summary

```text
API client
  | HTTP(S), Authorization: Bearer <REQUEST_TOKEN>
  v
web (Bun, long-lived process)
  |-- WebSocket /ws/app <--- app instance A (REQUEST_TOKEN = A) ---> upstream at LOCAL_URL + LOCAL_TOKEN
  |-- WebSocket /ws/app <--- app instance B (REQUEST_TOKEN = B) ---> upstream at LOCAL_URL + LOCAL_TOKEN
  `-- WebSocket /ws/app <--- app instance C (REQUEST_TOKEN = C) ---> upstream at LOCAL_URL + LOCAL_TOKEN
```

Key design decisions:

- The web project never calls the AI API directly. It only relays bytes between HTTP clients and the selected app over WebSocket.
- Neither project parses OpenAI or Anthropic request/response payloads. This keeps chat completions, messages, embeddings, SSE streams, and future compatible endpoints transparently supported.
- `CONNECTION_KEY` authenticates an app connection. `REQUEST_TOKEN` identifies and routes to a specific app instance.
- All interactive relay data uses one WebSocket connection per app instance. HTTP requests are multiplexed with unique request IDs.
- The web routing table is held in memory. Deploy the web project as a single long-lived process; see [Deployment Constraints](#deployment-constraints).

## Starting Point

The repository currently contains scaffolding only:

- `web/index.ts` with the default Bun starter.
- `web/package.json` and `web/tsconfig.json`.
- `app/source/app.d` with a default D `writeln` program that is not `betterC` compatible.
- `app/dub.json` with default metadata.
- No `build.bat`, `release/`, or implementation modules yet.

## Contract Notes and Assumptions

1. **Upstream URL composition.** `docs/base_features.md` defines the upstream base as `LOCAL_URL + LOCAL_TOKEN`, concatenated directly without an inserted separator. To reach individual API endpoints, this implementation appends the forwarded request path and query to that base:

   ```text
   upstream target = (LOCAL_URL + LOCAL_TOKEN) + requestPath + requestQuery
   ```

   Example with `LOCAL_URL=http://127.0.0.1:8080/`, `LOCAL_TOKEN=gateway-token`, and an incoming request to `/v1/chat/completions?foo=1`:

   ```text
   http://127.0.0.1:8080/gateway-token/v1/chat/completions?foo=1
   ```

   No slash or other separator is inserted automatically between `LOCAL_URL` and `LOCAL_TOKEN`. The configured values must therefore form a valid URL base prefix. If the local deployment expects `LOCAL_URL + LOCAL_TOKEN` to be the complete request target with no endpoint suffix, confirm this rule before coding.

2. **`REQUEST_TOKEN` is required for routing.** Each app instance must have its own non-empty `REQUEST_TOKEN`, unique among connected instances. The web project routes an incoming request only when its bearer token matches a connected instance.

3. **Token location.** Routing uses only the `Authorization: Bearer <token>` request header. Anthropic clients that normally use `x-api-key` must be configured to send a bearer token for proxy authentication. The `x-api-key` header, if present, is forwarded unchanged to the local API.

4. **Missing configuration behavior.** The app applies the "create `config.ini` if missing, then exit" behavior on every startup, not only when Windows launches it through a double-click. Detecting double-click reliably is fragile; path-based startup behavior is deterministic and covers the required double-click case.

5. **In-memory registry.** Token-to-app mappings exist only while the web process is running and while the app connection is open. After a web restart or redeploy, apps reconnect and register again.

## Shared Protocol

Implement this protocol identically in TypeScript and D. Because the two languages cannot share source directly, keep the message types, limits, close codes, and binary layout in mirrored constants and cover them with integration tests.

### Endpoint and URL Derivation

- Web exposes WebSocket upgrade at `/ws/app`.
- The app derives its WebSocket URL from `config.ini` `URL`:
  1. Parse `URL`; require an `http://` or `https://` URL.
  2. Change `http` to `ws` and `https` to `wss`.
  3. Preserve host, port, and any base path; remove trailing slashes.
  4. Append `/ws/app`.
- Examples:
  - `https://your-web-project.vercel.app` -> `wss://your-web-project.vercel.app/ws/app`
  - `http://localhost:3000` -> `ws://localhost:3000/ws/app`
  - `https://example.com/base/` -> `wss://example.com/base/ws/app`

Use `wss://` and normal certificate validation for every non-local deployment. Never disable TLS verification.

### Protocol Version and Initial Constants

These are internal protocol/implementation constants, not additional `config.ini` fields.

| Constant | Initial value |
| --- | --- |
| `PROTOCOL_VERSION` | `1` |
| `WS_PATH` | `/ws/app` |
| `REGISTRATION_TIMEOUT_MS` | `5000` |
| `HEARTBEAT_INTERVAL_MS` | `20000` |
| `HEARTBEAT_TIMEOUT_MS` | `60000` |
| `MAX_CONTROL_MESSAGE_BYTES` | `262144` (256 KiB) |
| `MAX_BINARY_PAYLOAD_BYTES` | `65536` (64 KiB, excluding the 16-byte ID prefix) |
| `MAX_REQUEST_BODY_BYTES` | `33554432` (32 MiB) |
| `MAX_HEADER_COUNT` | `128` |
| `MAX_HEADER_BYTES` | `65536` |
| `RESPONSE_HEADER_TIMEOUT_MS` | `120000` |
| `MAX_PENDING_REQUESTS_PER_APP` | `64` |
| `MAX_STREAM_BUFFER_BYTES_PER_REQUEST` | `4194304` (4 MiB) |
| `MAX_OUTBOUND_WS_QUEUE_BYTES` | `4194304` (4 MiB) |
| WebSocket protocol compression | Disabled (`perMessageDeflate: false`) |

### Connection Registration

Registration is an application-level handshake after the WebSocket opens. It is not carried in the URL or HTTP headers, which avoids leaking secrets in access logs.

1. App opens the WebSocket connection to the derived URL.
2. App sends a text message as its first frame:

   ```json
   {
     "type": "register",
     "protocol": 1,
     "connectionKey": "<CONNECTION_KEY from config.ini>",
     "requestToken": "<REQUEST_TOKEN from config.ini>"
   }
   ```

3. Web requires this message within `REGISTRATION_TIMEOUT_MS`. The connection state starts as `awaiting_registration`; only `register` is accepted in that state.
4. Web validates:
   - `protocol` equals `1`;
   - `connectionKey` equals the web environment variable `CONNECTION_KEY`;
   - `requestToken` is a non-empty string within the token length limit (recommend 512 bytes);
   - no other connection currently has the same `requestToken`.
5. On success, web stores the mapping from token hash to this connection, marks the connection `ready`, and sends:

   ```json
   { "type": "registered", "protocol": 1 }
   ```

6. App must not send relay messages until it receives `registered`.
7. On failure, web sends an optional error message and closes the WebSocket with a private close code:

   | Close code | Meaning |
   | --- | --- |
   | `4400` | Malformed message, unsupported protocol, or invalid registration |
   | `4401` | Missing or incorrect `CONNECTION_KEY` |
   | `4409` | `requestToken` is already registered by another active connection |
   | `1000` | Normal shutdown |
   | `1001` | Web is shutting down |

   Close reasons must not contain keys, tokens, or other secrets.
   If a duplicate token connects, reject the new connection and keep the existing registration active.

### Heartbeats

- Web sends `{"type":"ping"}` every `HEARTBEAT_INTERVAL_MS` to registered apps.
- App replies immediately with `{"type":"pong"}`.
- Web closes and unregisters a connection that produces no pong or other valid message for `HEARTBEAT_TIMEOUT_MS`.
- App treats a connection as dead and reconnects if no server ping or other message arrives for `HEARTBEAT_TIMEOUT_MS`.
- Use application-level JSON ping/pong so behavior is explicit and testable. WinHTTP/protocol-level ping frames may still be handled automatically by the runtime.

### Relay Message Types

All control messages are WebSocket text frames containing UTF-8 JSON. Unknown `type` values are protocol errors. All messages have a maximum control size of `MAX_CONTROL_MESSAGE_BYTES`.

#### `request_start` (web -> app)

```json
{
  "type": "request_start",
  "id": "9f1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e",
  "method": "POST",
  "path": "/v1/chat/completions",
  "query": "?foo=1",
  "headers": [
    ["content-type", "application/json"],
    ["authorization", "Bearer <REQUEST_TOKEN>"],
    ["accept", "text/event-stream"]
  ],
  "bodyLength": 123
}
```

- `id`: 32 lowercase hexadecimal characters representing a random 16-byte request ID. Web generates a new ID for every request.
- `method`: HTTP method from the incoming request.
- `path`: raw path beginning with `/`.
- `query`: raw query string including a leading `?`, or an empty string.
- `headers`: array of `[name, value]` pairs after hop-by-hop filtering.
- `bodyLength`: exact byte length of the request body that follows.

#### Request body binary frames (web -> app)

- After `request_start`, web sends zero or more binary frames containing request body bytes.
- Each binary frame starts with the raw 16-byte request ID, followed by payload bytes:

  ```text
  +----------------------+---------------------------+
  | 16-byte request ID   | body chunk (1..64 KiB)    |
  +----------------------+---------------------------+
  ```

- Empty chunks are not sent. If `bodyLength` is `0`, no body frames are sent.
- App appends chunks for the matching request ID until `request_end`.

#### `request_end` (web -> app)

```json
{ "type": "request_end", "id": "9f1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e" }
```

The app verifies that the received body length equals `bodyLength`, then queues the request for an upstream worker.

#### `response_start` (app -> web)

```json
{
  "type": "response_start",
  "id": "9f1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e",
  "status": 200,
  "statusText": "OK",
  "headers": [
    ["content-type", "text/event-stream"],
    ["cache-control", "no-cache"]
  ]
}
```

Sent once final upstream response headers are available.

#### Response body binary frames (app -> web)

- Same layout as request body frames: raw 16-byte request ID followed by payload bytes.
- App reads the upstream response in chunks of at most 32 KiB. Web rejects payloads larger than `MAX_BINARY_PAYLOAD_BYTES`.
- Web forwards the bytes to the original HTTP client without decoding, recompressing, or buffering the whole response.

#### `response_end` (app -> web)

```json
{ "type": "response_end", "id": "9f1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e" }
```

May include `"canceled": true` when the app stopped because it received `cancel`.

#### `response_error` (app -> web)

```json
{
  "type": "response_error",
  "id": "9f1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e",
  "status": 502,
  "code": "upstream_unreachable",
  "message": "Could not connect to LOCAL_URL"
}
```

- Before `response_start`, web maps this to an HTTP error response with a safe status code (`400`, `413`, `502`, `503`, or `504`) and JSON error body.
- After `response_start`, web aborts the client response stream because HTTP status and headers have already been sent.
- `message` must be safe to return to clients. Do not include configuration values, keys, tokens, or raw upstream headers in it.

#### `cancel` (web -> app)

```json
{ "type": "cancel", "id": "9f1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e" }
```

Sent when the client disconnects or the web aborts a slow/failed relay. The app marks the job canceled, aborts its upstream request, and sends `response_end` with `"canceled": true` if the connection is still open. Late response frames for an unknown or already completed ID are ignored by web; late `cancel` messages for an already completed job are ignored by app.

### Validation Rules

- Reject text messages that are not valid JSON or have unknown/missing required fields.
- Reject request IDs that are not 16 bytes, duplicate active request IDs, request-body frames for unknown IDs, frames after `request_end`, and total body size exceeding `bodyLength` or `MAX_REQUEST_BODY_BYTES`.
- Web ignores response binary frames for IDs that are no longer pending, because they can legitimately arrive after `cancel` or a client disconnect. Do not treat those late frames as a protocol violation.
- Reject duplicate header names only if they carry conflicting singleton headers; preserve repeated headers such as `set-cookie` as separate pairs. At minimum, reject CR/LF/NUL in header names and values.
- Reject `path` values that do not begin with `/` or contain control characters.
- One WebSocket connection carries many requests; never block the reader thread/task while sending or processing an upstream request.

## Web Implementation (Bun)

### Proposed Module Layout

```text
web/
  index.ts                    # thin bootstrap importing src/main.ts
  src/
    main.ts                   # config loading, server startup, shutdown
    config.ts                 # environment variables and constants
    server.ts                 # Bun.serve HTTP + WebSocket routing
    protocol.ts               # message types, validation, IDs, binary frame helpers
    registry.ts               # token-hash -> app session map
    wsSession.ts              # registration, heartbeat, WS lifecycle
    httpProxy.ts              # HTTP request admission, relay, response streaming
    pendingRequests.ts        # per-request streams, timeouts, cleanup
    headers.ts                # bearer parsing, hop-by-hop header filtering
    errors.ts                 # JSON error responses
    log.ts                    # structured logging with secret redaction
  tests/
    ...
```

Use Bun/TypeScript only; no additional runtime dependency is required for WebSocket or HTTP handling.

### Module Responsibilities

| Module | Responsibility |
| --- | --- |
| `config.ts` | Reads and validates `CONNECTION_KEY` from the web environment. Reads `PORT` (default `3000`) and exposes protocol constants. Fails startup if `CONNECTION_KEY` is missing or empty. Never logs the key. |
| `server.ts` / `main.ts` | Configures `Bun.serve` with `fetch` and WebSocket handlers. Upgrades requests to `/ws/app`; sends all other paths to `httpProxy`. Handles SIGINT/SIGTERM cleanup. |
| `wsSession.ts` | Handles WebSocket `open`, `message`, `close`, and errors. Enforces registration timeout, first-message rules, key verification, token validation, heartbeat, unregistering, and failing pending requests on disconnect. |
| `registry.ts` | Stores active registrations keyed by SHA-256 hash of `REQUEST_TOKEN`. Provides `findByTokenHash`, `register`, and safe `unregister(ws, tokenHash)`. Rejects a token that is already active. |
| `protocol.ts` | Defines protocol constants and TypeScript message unions. Validates incoming JSON and binary frames, creates 16-byte request IDs, and serializes text messages. |
| `headers.ts` | Parses `Authorization: Bearer <token>`, filters hop-by-hop headers in both directions, validates header pairs, and keeps repeated headers. |
| `httpProxy.ts` | Authenticates and routes each HTTP request, buffers the request body with limits, sends `request_start`/body/`request_end` to the selected app, and turns app messages into a streaming `Response`. |
| `pendingRequests.ts` | Holds per-request stream state, resolves header waits, serializes app events into the `ReadableStream`, enforces buffer limits, handles timeouts, and cleans up. |
| `errors.ts` | Produces consistent JSON error bodies and safe HTTP status mappings. |
| `log.ts` | Emits structured logs (request ID, method, path, token fingerprint, status, duration, close code). Redacts `Authorization`, `CONNECTION_KEY`, and tokens. |

### Web Implementation Steps

#### 1. Configuration and Startup

1. Read `CONNECTION_KEY` from `process.env`; trim nothing unless documented, but reject missing/empty values.
2. Read `PORT` (default `3000`); optionally bind to `0.0.0.0` as required by the deployment platform.
3. Define the protocol constants from the shared protocol table in one place.
4. Start `Bun.serve` with WebSocket support:
   - WebSocket options disable per-message compression and set payload/backpressure limits compatible with the protocol limits.
   - `fetch(request, server)` checks for `/ws/app`:
     - If the request is a WebSocket upgrade, call `server.upgrade(request, { data: ... })`.
     - If `/ws/app` is requested without an upgrade, return `426 Upgrade Required`.
     - For every other path, call `httpProxy.handle(request)`.
5. Register signal handlers to close app sockets and fail active streams cleanly during shutdown.

#### 2. App Registration and Session Lifecycle

1. On WebSocket `open`, create a session in `awaiting_registration`, record the open time, and schedule a `REGISTRATION_TIMEOUT_MS` timer.
2. On the first text message, parse and validate `register`. Any non-register message or second register closes with `4400`.
3. Compare `connectionKey` with the web environment key using constant-time comparison. A practical approach is hashing both values with SHA-256 and comparing equal-length digests using `crypto.timingSafeEqual`; never use `===` on the raw secret.
4. Validate `requestToken` (non-empty, bounded length, no control characters). Compute its SHA-256 hash for registry storage and logging fingerprints.
5. Call `registry.register(tokenHash, session)`:
   - If accepted, clear the registration timer, mark the session `ready`, send `registered`, and start heartbeat tracking.
   - If duplicate, send an error notification if practical and close with `4409`; do not disturb the existing session.
   - On bad key or bad protocol, close with `4401` or `4400`.
6. From this point, handle only `pong`, binary response chunks, and control messages allowed for registered sessions. Unexpected messages are protocol violations; log and close with `4400`.
7. On `close`:
   - Unregister only if the registry still points to this exact session.
   - For every pending request owned by this session, fail header waits with `502` and error active response streams.
   - Remove timers and release stream buffers.
8. Heartbeat: every `HEARTBEAT_INTERVAL_MS`, send `ping` to ready sessions; update `lastSeen` on any valid message; close sessions whose `lastSeen` is older than `HEARTBEAT_TIMEOUT_MS`. Keep heartbeat timers efficient (one interval loop over sessions is preferable to one timer per connection).

#### 3. Incoming Request Admission and Routing

In `httpProxy.handle(request)`:

1. Parse `Authorization`:
   - Require a single valid bearer credential: scheme case-insensitive, followed by a non-empty token.
   - Missing, malformed, or unsupported scheme returns `401` JSON `authentication_error`.
2. Hash the token with SHA-256 and look it up in the registry.
3. If no active app session matches, return `401` JSON `authentication_error` without reading or forwarding the body. Do not reveal whether a related token exists or is merely offline.
4. Record the matched `AppSession` and its WebSocket.
5. Read the request body with a hard limit:
   - If `Content-Length` is present and exceeds `MAX_REQUEST_BODY_BYTES`, return `413` before reading.
   - Otherwise read the body stream incrementally, aborting with `413` once the limit is exceeded.
   - Empty bodies are allowed.
   - Buffer the body because the app sends an upstream request with a known body length; AI API JSON bodies are small compared with the cap.
6. Generate a random 16-byte request ID and encode it as 32 lowercase hex characters JSON-side and raw 16 bytes for binary frames.
7. Check the session's pending request limit. If full, return `503` JSON `overloaded`.
8. Create the pending request entry and attach it to the session before sending any frame.
9. Send over the selected WebSocket, in order:
   - `request_start` with filtered end-to-end headers (remove hop-by-hop headers, `host`, and `content-length`; `bodyLength` carries the size);
   - body binary frames of at most 32 KiB each;
   - `request_end`.
10. If sending fails because the socket closed, remove the pending entry and return `502` JSON `app_disconnected`.

#### 4. Response Streaming and API Compatibility

1. Wait for one of:
   - `response_start`: resolve headers and create the streaming `Response`;
   - `response_error`: return a mapped JSON error response;
   - session close: return `502`;
   - `RESPONSE_HEADER_TIMEOUT_MS`: send `cancel`, remove pending state, return `504`.
2. On `response_start`:
   - Validate status (`100`-`599`, excluding `1xx` since only final responses are forwarded), status text, and headers.
   - Filter hop-by-hop response headers and stale `content-length`/`transfer-encoding`; let the Bun response stream set framing.
   - Preserve headers important to API clients: `content-type`, `content-encoding`, `cache-control`, `retry-after`, rate-limit headers, request IDs, `set-cookie` (repeated), and other end-to-end headers.
   - Build a `ReadableStream<Uint8Array>` whose controller is owned by the pending request. Return `new Response(stream, { status, statusText, headers })`.
3. On each response binary frame for the ID, enqueue the payload bytes immediately. For SSE, this preserves chunk timing and avoids buffering the entire stream.
4. Track queued bytes not yet consumed by the client. If buffered bytes exceed `MAX_STREAM_BUFFER_BYTES_PER_REQUEST`, send `cancel`, error the stream, and clean up so a slow client cannot exhaust memory.
5. On `response_end`, close the stream and remove the pending entry. Ignore late frames for that ID.
6. On `response_error` before `response_start`, return an error with the app-supplied safe status (or `502`). After `response_start`, call `controller.error(...)` and send `cancel` if not already canceled.
7. Wire client disconnects:
   - Listen to `request.signal` abort and stream `cancel` callbacks.
   - Send `cancel` to the app, remove pending state, and ignore late chunks for that ID.
8. Handle `HEAD` and bodiless responses correctly; do not send response body frames for `HEAD`.
9. Never apply compression middleware or transform response bytes. If the upstream sends gzip/SSE/etc., pass the bytes and `content-encoding`/`content-type` through untouched.

#### 5. Error Mapping

Use a consistent JSON error shape, for example:

```json
{
  "error": {
    "type": "authentication_error",
    "code": "invalid_request_token",
    "message": "Missing or invalid bearer token"
  }
}
```

| Condition | HTTP status |
| --- | --- |
| Missing/malformed bearer token or no active app with matching token | `401` |
| Malformed request or header | `400` |
| Request body over limit | `413` |
| Web cannot accept more pending requests | `503` |
| Selected app disconnects before response headers | `502` |
| No response headers from app before timeout | `504` |
| Local API returns an HTTP error | Pass through local status, headers, and body |
| App reports upstream connection/timeout error | `502` / `504` as reported |

Error responses should be small, UTF-8 JSON and must never include secrets, configuration values, or stack traces.

#### 6. Web Security and Robustness Checks

- Hash tokens before using them as map keys; log at most an 8-16 hex character fingerprint.
- Do not log query strings if they may contain credentials unless logs are redacted; at minimum never log `Authorization`.
- Use constant-time comparison for `CONNECTION_KEY`.
- Enforce all protocol size limits before allocating/forwarding large buffers.
- Ensure a malformed message from one app cannot crash the server or affect other sessions; close only the offending session.
- Validate that only one registration occurs per WebSocket and that registration happens within the timeout.

## App Implementation (D with `betterC`)

### `betterC` Constraints

`app/` must compile and link with D's `-betterC` mode. The implementation therefore must not rely on:

- garbage-collected allocations (`new`, GC-managed dynamic arrays, associative arrays);
- D exceptions and stack unwinding (`try`/`catch`/`throw`, `scope(exit)` where it emits unwinding);
- RTTI, `TypeInfo`, module constructors/destructors, or runtime initialization;
- Phobos features that require the D runtime.

Use:

- fixed-size structs, slices, and manually allocated buffers via `malloc`/`realloc`/`free` or Win32 heap APIs;
- `core.stdc.*` and explicit `extern(C)` Win32/WinHTTP bindings;
- error codes/booleans instead of exceptions;
- explicit initialization functions called from `main`.

The console entry point should be a C-style `extern(C) int main(int argc, char** argv)` (verified compatible with DMD `-betterC`). Avoid `std.stdio`; use `core.stdc.stdio` / `printf`/`fprintf` or Win32 console output.

### Proposed Module Layout

```text
app/
  source/
    app.d                 # entry point, startup flow, top-level shutdown
    config.d              # config path resolution, template creation, INI parsing, validation
    protocol.d            # JSON parser/writer for control messages, binary frame helpers
    ws_client.d           # WinHTTP WebSocket connect, register, receive loop, heartbeat, reconnect
    upstream.d            # WinHTTP HTTP request creation and streamed response reading
    relay.d               # job registry, bounded queues, worker threads, cancellation
    sync.d                # CRITICAL_SECTION/event/thread wrappers for betterC
    buffers.d             # byte buffer, growable arrays, manual memory helpers
    winhttp_defs.d        # extern(C) WinHTTP types/functions/constants
    win32_defs.d          # module path, file I/O, console, thread primitives if not imported
  dub.json                # metadata and mirrored betterC flags for IDE consistency
```

`build.bat` is the authoritative build. Keep `dub.json` consistent if it is used by editors or developers.

### Startup and `config.ini` Lifecycle

Implement this flow in `app.d` + `config.d`:

1. Resolve the executable directory with `GetModuleFileNameW`, strip the executable name, and append `config.ini`. The file is always located next to the executable, not relative to the current working directory.
2. Check whether `config.ini` exists (for example with `GetFileAttributesW` or `CreateFileW`).
3. **If it does not exist:**
   - Create it with exclusive creation semantics (`CREATE_NEW`).
   - Write the template with all five fields in the documented order and no secret values:

     ```ini
     ; Fill in these values, save the file, then start the app again.
     URL=
     CONNECTION_KEY=
     REQUEST_TOKEN=
     LOCAL_URL=
     LOCAL_TOKEN=
     ```

   - Flush/close the file, print a short message to the console indicating that `config.ini` was created and that the app will now exit, and return exit code `0` without connecting anywhere.
   - If creation fails (permissions, read-only directory, etc.), print an error and return a non-zero exit code.
4. **If the file exists:**
   - Read it fully with a size cap (recommend 64 KiB). Accept UTF-8 with or without a BOM and both CRLF and LF.
   - Never modify or overwrite an existing invalid file.
   - Parse each non-empty line:
     - Strip the optional UTF-8 BOM on the first line.
     - Ignore full-line comments beginning with `;` or `#`; do not strip inline comments because secrets may contain those characters.
     - Trim spaces/tabs around key and value.
     - Split at the first `=`. Values may contain additional `=` characters.
     - Accept keys case-insensitively or require exact documented names; be consistent and document the choice.
     - Reject duplicate known keys.
     - Warn and ignore unknown keys rather than failing startup.
   - Validate required fields: `URL`, `CONNECTION_KEY`, `REQUEST_TOKEN`, `LOCAL_URL`, `LOCAL_TOKEN` must all be present and non-empty.
   - Validate `URL` and `LOCAL_URL` use `http://` or `https://`; reject control characters/newlines in all values; reject whitespace inside `CONNECTION_KEY` and `REQUEST_TOKEN` (bearer token grammar).
   - If validation fails, print every invalid field name and the reason without printing secret values, then return non-zero exit code and do not connect.
5. On valid configuration, continue startup:
   - Derive the WebSocket URL from `URL` + `/ws/app`.
   - Keep configuration values in owned/static-lifetime buffers for the process lifetime.
   - Connect and register. Configuration errors are fatal; transient network errors are retried.

### WebSocket Client

Implement `ws_client.d` with WinHTTP's WebSocket API (Windows 8+): `WinHttpOpen`, `WinHttpConnect`, `WinHttpOpenRequest` with WebSocket upgrade option, `WinHttpSendRequest`, `WinHttpReceiveResponse`, `WinHttpWebSocketCompleteUpgrade`, `WinHttpWebSocketSend`, `WinHttpWebSocketReceive`, and `WinHttpWebSocketClose`.

Required behavior:

1. **Connect:**
   - Use TLS (`WINHTTP_FLAG_SECURE`) for `wss://`/`https://`; keep default certificate validation.
   - Apply finite resolve/connect/send/receive timeouts.
   - Fail cleanly on non-`101` upgrade responses.
2. **Register:**
   - Immediately send `register` with `protocol`, `connectionKey`, and `requestToken`.
   - Wait for `registered` while enforcing `REGISTRATION_TIMEOUT_MS`; reject any other initial message.
3. **Receive loop:**
   - Run a dedicated reader thread blocked in `WinHttpWebSocketReceive`.
   - Reassemble fragmented UTF-8/binary messages using manual buffers bounded by the protocol limits.
   - Dispatch text control messages to registration, heartbeat, relay, or cancel handling.
   - Dispatch binary frames to the relay job identified by the first 16 bytes.
   - Handle close frames, transport errors, and timeouts by transitioning to disconnected state.
4. **Send path:**
   - Serialize all outgoing frames through one outbound queue and one writer thread, or through a single mutex around send calls. A writer queue with a bounded byte budget is preferred because worker threads can block when the socket is slow instead of interleaving partial messages or growing memory without bound.
   - Prioritize heartbeat/control frames over large response chunks so pings/pongs are not delayed behind bulk streaming.
   - Check every `WinHttpWebSocketSend` result; on failure, mark the connection dead and fail all jobs.
5. **Heartbeat and liveness:**
   - Reply `pong` to each `ping` immediately.
   - Track last message/ping time. If no server traffic arrives within `HEARTBEAT_TIMEOUT_MS`, close handles and reconnect.
   - Verify that the receive loop wakes periodically (receive timeout or watchdog thread) so it can notice a silent peer.
6. **Reconnect policy:**
   - On transport failure, close all WinHTTP handles, abort active upstream jobs, and retry with exponential backoff (for example 1 s, 2 s, 4 s ... capped at 30 s, plus jitter).
   - Reset backoff after a successful `registered`.
   - On `4401` (bad key), `4409` (duplicate token), or `4400` (protocol/config incompatibility), print a clear error and exit rather than looping forever; these require configuration or operator action.
   - On web shutdown (`1001`) or normal close (`1000`), reconnect with backoff unless the process is terminating.

### Request Relay and Upstream Streaming

Implement `relay.d` and `upstream.d` with a small worker pool and explicit ownership:

- One reader thread receives WebSocket messages.
- A fixed worker pool (initial suggestion: 4 threads) performs synchronous WinHTTP upstream requests.
- A bounded job queue holds requests ready for workers; reject new work with `response_error` (`503`) when the active job limit or queue is full.
- A writer queue/thread sends all WebSocket frames.

#### Job Lifecycle and Ownership

1. On `request_start`, verify state is registered, ID is new, limits are respected, and headers/fields are valid. Allocate a `Job` in the job registry.
2. On binary request frames, look up the job by 16-byte ID and append bytes up to `bodyLength`/`MAX_REQUEST_BODY_BYTES`. Reject excess or frames after `request_end`.
3. On `request_end`, verify received length equals `bodyLength`. Mark the job ready and enqueue it for a worker.
4. The registry owns the job while active. The reader, workers, and cancel handling only mutate fields under a per-job mutex or while holding the registry lock; never free a job from more than one path.
5. On completion, worker/cancel handling removes the job from the registry under lock, frees all buffers/handles, and releases the job exactly once.

#### Upstream URL and Request Construction

1. Build the upstream base once at startup: `localBase = LOCAL_URL + LOCAL_TOKEN` by direct string concatenation with no inserted separator.
2. For each job, build the target URL as `localBase + path + query`.
3. Validate the resulting target starts with `http://` or `https://`; otherwise send `response_error` (`502`, `invalid_local_url`).
4. Create a WinHTTP request using the incoming method/path/query:
   - Use `WINHTTP_FLAG_SECURE` for `https`.
   - Disable automatic redirect following (`WINHTTP_OPTION_REDIRECT_POLICY_NEVER`) so redirects are returned to the caller, not hidden.
   - Do not enable automatic content decompression; relay raw upstream bytes and headers.
   - Set connect/send/receive timeouts. Keep response-read timeouts finite and cancellation-aware.
5. Add filtered end-to-end request headers using `WinHttpAddRequestHeaders`:
   - Exclude hop-by-hop headers (`connection`, `keep-alive`, `proxy-*`, `te`, `trailer`, `transfer-encoding`, `upgrade`), `host`, and `content-length`.
   - Preserve `authorization`, `content-type`, `accept`, `anthropic-version`, `x-api-key`, and all other end-to-end headers.
   - Reject CR/LF/NUL in names/values so header injection is impossible.
6. Send the buffered body with `WinHttpSendRequest` and the exact body length.
7. Call `WinHttpReceiveResponse`. Skip any informational responses and use the final status. Treat failure before final headers as `response_error` with an appropriate safe status/code (`502` unreachable, `504` timeout, etc.).

#### Response Streaming

1. Query final status code, status text, and raw response headers.
2. Parse raw headers into `[name, value]` pairs, filter hop-by-hop headers and stale `content-length`/`transfer-encoding`, and send `response_start` through the writer queue.
3. Loop while the response body has data:
   - Use `WinHttpQueryDataAvailable` and `WinHttpReadData` with a 32 KiB buffer.
   - Check the per-job `cancel` flag before and after each blocking call.
   - Send each non-empty chunk as a binary frame: raw 16-byte ID + bytes, capped so payload is at most 32 KiB.
   - If the writer queue is full, block the worker; this backpressures WinHTTP reads and the upstream server rather than buffering without bound.
4. When the upstream read completes with zero bytes, send `response_end`.
5. On an upstream error after `response_start`, send `response_error`; the web aborts the already-started client stream. Before `response_start`, return a proper HTTP error through `response_error`.
6. On `cancel`:
   - Set the job's cancel flag and wake the worker.
   - Abort the upstream request safely; a practical approach is short receive timeouts plus checking the flag, or closing the request handle when the worker owns/observes the cancellation. Do not close handles concurrently from two threads without synchronization.
   - Send `response_end` with `"canceled": true` if the WebSocket is still ready, then remove and free the job.
7. On WebSocket disconnect, mark all jobs canceled, abort their upstream requests, and free all jobs before reconnecting.

#### JSON and Memory Helpers

- Implement a small, bounded JSON parser/serializer for the protocol in `protocol.d`, or vendor a C JSON library compiled/linked into the betterC app. Do not use GC-backed `std.json`.
- Keep generated JSON fields deterministic and escape strings correctly (`"`, `\`, control characters). Request IDs are hex, so they never need escaping.
- Use growable manual byte buffers with hard maximum sizes for bodies, control frames, and header lists.
- Check every allocation; on allocation failure, reject the affected request with `503` or terminate cleanly with a logged error, never crash other jobs.
- Do not print secrets in logs or error messages.

## End-to-End Implementation Flow

1. `build.bat` builds the web bundle into `release/web/` and the `betterC` app executable into `release/app/app.exe`.
2. A user starts `release/app/app.exe` with no adjacent `config.ini`. The app creates the template and exits.
3. The user fills in `URL`, `CONNECTION_KEY`, `REQUEST_TOKEN`, `LOCAL_URL`, and `LOCAL_TOKEN`, then starts the app again.
4. The app validates the configuration and opens a WebSocket to `<URL-derived>/ws/app`.
5. The app sends `register`. Web verifies `CONNECTION_KEY`, validates `REQUEST_TOKEN`, checks uniqueness, registers the session, and replies `registered`.
6. Additional app instances start with different `REQUEST_TOKEN` values and register their own WebSocket connections.
7. A client sends an API request to the public web URL with `Authorization: Bearer <REQUEST_TOKEN>`.
8. Web hashes the bearer token, finds the matching active app session, or returns `401` if none matches.
9. Web reads the request body within limits, generates a request ID, registers pending stream state, and sends `request_start`, binary body chunks, and `request_end` over the selected app's WebSocket.
10. The app reader assembles the body, queues a job, and a worker sends an upstream HTTP request to `(LOCAL_URL + LOCAL_TOKEN) + path + query`.
11. The local API responds. The app sends `response_start` with status and headers, streams body chunks as binary frames, and sends `response_end`.
12. Web returns a streaming HTTP response as soon as `response_start` arrives, immediately enqueues each chunk for the caller, and closes the stream on `response_end`.
13. If the client cancels, the web sends `cancel` and frees pending state; the app aborts the upstream request and frees the job. If the app disconnects, web fails pending requests and cleans up its registry entry.

## Build and Release

### `build.bat` Steps

Implement `build.bat` at the repository root. It must be idempotent, fail fast, and return a non-zero exit code if any step fails.

1. Switch to the repository root based on the script path (`cd /d "%~dp0"`), not the caller's current directory.
2. Check that required tools are available (`bun` and `dmd`); print an actionable error and exit on missing tools.
3. Clean and recreate build output directories:
   - `release\web\`
   - `release\app\`
   Do not use a broad delete that could remove unrelated files outside `release`.
4. Build the web project:
   - Install locked dependencies in `web/` (for example `bun install --frozen-lockfile`).
   - Run a production bundle into `release\web\` (for example `bun build index.ts --target=bun --outdir=..\release\web --minify`).
   - Copy any runtime metadata/assets the web release needs (for example `vercel.json` if deployment uses the bundled output); do not copy `node_modules` into the release unless required by the chosen deployment layout.
   - Confirm the output entry file exists and can be started with `bun release\web\<entry>.js`.
5. Build the app:
   - Create the object output directory (`temp\build\app-obj` in the example below).
   - Invoke DMD directly with `-betterC` and all app source files. Example shape:

     ```bat
     dmd -betterC -O -release -inline -w -od=temp\build\app-obj -of=release\app\app.exe app\source\app.d app\source\config.d app\source\protocol.d app\source\ws_client.d app\source\upstream.d app\source\relay.d app\source\sync.d app\source\buffers.d app\source\winhttp_defs.d app\source\win32_defs.d -Lwinhttp.lib
     ```

     A response file listing source files is acceptable if file names change. `-Lwinhttp.lib` (or `pragma(lib, "winhttp.lib")`) supplies WinHTTP.
   - Do not copy a sample `config.ini` into `release\app\`; its absence is required for first-run template creation.
   - Confirm `release\app\app.exe` exists.
6. Print a concise success summary listing `release\web` and `release\app`. On failure, print the failing step and exit with a non-zero code.

### Release Layout and Verification

Expected generated layout after a successful build:

```text
release/
  web/          # runnable production bundle of the Bun web project
  app/
    app.exe     # D console application compiled with betterC
```

Build acceptance checks:

- `build.bat` run on a clean checkout creates both directories and exits `0`.
- Running it twice succeeds and does not leave stale files from removed sources.
- `app.exe` is compiled with `-betterC`; verify by inspecting the build command and checking the executable does not require Phobos/druntime DLLs. Only standard Windows system DLLs (including WinHTTP) should be needed.
- `release/app` contains no `config.ini`.
- Starting the web bundle runs the server, and starting `app.exe` on a clean `release/app` creates `config.ini` and exits.

## Testing Plan

### 1. Web Unit Tests (Bun)

Add tests under `web/tests/` covering:

- bearer parsing: valid token, lowercase `bearer`, extra spaces, missing header, wrong scheme, empty token, multiple authorization headers;
- header filtering: hop-by-hop removal, `set-cookie` preservation, invalid CR/LF rejection;
- protocol validation: malformed JSON, unknown type, oversized control message, invalid ID, oversized binary chunk, extra fields where disallowed;
- registry: register/find/unregister, duplicate token rejection, stale close not removing a newer session;
- token hashing/fingerprinting: raw token is never used as a log value or map key.

### 2. Web WebSocket Integration Tests

Use Bun's WebSocket client or a small test app simulator to verify:

1. Wrong `CONNECTION_KEY` closes with `4401` and never registers.
2. App that does not register within the timeout is closed and removed.
3. Duplicate `REQUEST_TOKEN`: second connection closes with `4409`; first remains usable.
4. Two apps with tokens A and B connect simultaneously:
   - request with token A is sent only to app A;
   - request with token B is sent only to app B;
   - request with token C or no token gets `401` and neither app receives frames.
5. App disconnect:
   - before `response_start`: HTTP caller receives `502`;
   - after `response_start`: response stream errors and cleanup runs.
6. Streaming: app sends `response_start`, then chunks separated by delays; client observes chunks before `response_end`; `response_end` closes the stream.
7. Client abort sends `cancel`; late chunks are ignored; pending state is removed.
8. Oversized request body returns `413` without sending frames.
9. Slow client and stream buffer limit trigger cancel/error rather than unbounded memory.
10. Heartbeat timeout closes a silent app and removes its route.
11. `HEAD` and non-streaming responses preserve correct behavior.
12. `Authorization`, `content-type`, `x-api-key`, and other end-to-end headers reach the app; hop-by-hop headers do not.

### 3. App Unit and Manual Tests

Because `betterC` limits D test facilities, complement manual tests with a small mock WebSocket server (can be a Bun script) and local mock HTTP upstream:

- **Config startup:** run `app.exe` in an empty directory -> `config.ini` template created, exit code `0`, process exits without network connection; file contains all five fields in order.
- **Existing invalid config:** blank or malformed `config.ini` -> clear validation errors, non-zero exit, file is not overwritten.
- **Config parsing:** BOM, CRLF/LF, comments, whitespace, values containing `=`, duplicate keys, unknown keys, missing keys, non-HTTP URL schemes.
- **Config path:** launching from a different working directory still uses the directory beside `app.exe`.
- **WebSocket client:** connects to `ws://` local test server and `wss://` test endpoint; rejects invalid TLS certificates; sends valid `register`; handles `registered`, `ping`/`pong`, close codes, fragmentation, and reconnects after server restart.
- **URL composition:** verify upstream target equals `LOCAL_URL + LOCAL_TOKEN + path + query`, including delimiter/path cases and query strings.
- **Request forwarding:** method, filtered headers, Authorization value, and body bytes reach the local upstream unchanged.
- **Response streaming:** SSE chunks from the mock upstream arrive at the mock web as separate binary frames before `response_end`; JSON/non-streaming responses complete normally.
- **Limits:** oversized request body, invalid binary frame, unknown request ID, and full job queue produce safe errors without crashing.
- **Cancellation:** `cancel` aborts a slow upstream request, frees the job, and does not emit chunks after `response_end`.
- **Concurrent requests:** multiple request IDs can be in flight on one app connection; chunks are delivered to the correct IDs.

### 4. End-to-End Acceptance Tests

With built artifacts from `build.bat`:

1. Start two app instances with different `REQUEST_TOKEN` values, different local upstream mock APIs, and the same `URL` and `CONNECTION_KEY`.
2. Start the web server (or deploy it to the target environment) with the same `CONNECTION_KEY`.
3. Use `curl` or official OpenAI/Anthropic SDKs against the public URL:
   - valid token A -> response comes from upstream A;
   - valid token B -> response comes from upstream B;
   - missing/wrong token -> rejected, no upstream call;
   - streaming (`stream: true`) -> chunks arrive incrementally and match upstream SSE output;
   - non-streaming request -> status code, content type, and JSON body are preserved.
4. Stop app A and send a request with token A -> rejected, while token B still works.
5. Restart app A -> it reconnects, re-registers, and token A works again.
6. Double-click/launch a freshly built `app.exe` with no `config.ini` -> template created and process exits; after filling config and relaunching, it registers successfully.

### 5. Build and Deployment Verification

- Run `build.bat` from the repository root and from another working directory; both succeed.
- Confirm `release/web` runs with Bun and serves the API/WebSocket endpoint.
- Confirm `release/app/app.exe` is a standalone `betterC` build requiring only Windows system DLLs.
- Deploy the web build to the target Vercel/public runtime and verify a real `wss://` app connection, a streaming request, and token rejection.

## Suggested Implementation Order

1. **Protocol and constants:** finalize message schemas, binary layout, limits, close codes, and the upstream URL composition rule.
2. **Web foundation:** `config.ts`, `server.ts`, `protocol.ts`, `registry.ts`, and `wsSession.ts` with fake-app tests for registration, key rejection, duplicate token, heartbeat, and cleanup.
3. **Web proxy:** `headers.ts`, `httpProxy.ts`, `pendingRequests.ts`, `errors.ts`, and `log.ts` with routing, body limits, streaming, cancellation, and backpressure tests.
4. **App foundation:** `config.d`, `sync.d`, `buffers.d`, `win32_defs.d`, and the template creation/exit path.
5. **App WebSocket client:** `winhttp_defs.d` + `ws_client.d` for connect, register, heartbeat, reconnect, and clean shutdown.
6. **App upstream relay:** `protocol.d`, `relay.d`, and `upstream.d` for job handling, WinHTTP upstream requests, response streaming, cancel, and memory ownership.
7. **Build automation:** `build.bat`, release layout, `betterC` verification, and removal of the default non-betterC `writeln` starter.
8. **End-to-end validation:** test against real OpenAI-compatible and Anthropic-compatible local servers, then validate the public deployment.

## Deployment Constraints

- **Long-lived process required.** The web project must hold WebSocket connections open and keep the token registry in process memory. It cannot run as independent short-lived serverless invocations that each own a separate empty registry. Confirm the target Vercel runtime supports long-lived WebSocket connections and a single always-on Bun instance; if it does not, run the web project as a single long-lived Bun service behind the public URL instead.
- **Single instance unless routing is redesigned.** If multiple web replicas run, an HTTP request can land on a replica that does not hold the selected app's WebSocket. Supporting horizontal scaling requires shared session routing or forwarding between replicas, which is outside this base feature set.
- **Apps reconnect after redeploy.** A web restart or redeploy drops all WebSockets. Apps must reconnect with backoff and re-register; requests in flight fail cleanly.
- **Public exposure.** Production app connections must use `wss://`. HTTP API clients connect over HTTPS. Tokens and keys must not appear in URLs, logs, or error messages.

## Definition of Done

- [ ] `web/` builds to `release/web/` and runs as a Bun server.
- [ ] `release/app/app.exe` is built from D source using `-betterC`.
- [ ] `build.bat` builds both outputs and fails non-zero on errors.
- [ ] `app.exe` creates a template `config.ini` and exits when the file is missing.
- [ ] App registers over WebSocket with matching `CONNECTION_KEY`; mismatches are rejected.
- [ ] Web supports multiple simultaneous app instances with distinct `REQUEST_TOKEN` values.
- [ ] Requests are routed only to the app matching the bearer token; unknown/missing tokens are rejected without forwarding.
- [ ] App constructs upstream requests from `LOCAL_URL + LOCAL_TOKEN` plus the forwarded path/query.
- [ ] Responses stream incrementally from the local API through app and web to the caller.
- [ ] Cancellation, disconnect, duplicate-token, limit, and malformed-message paths clean up without crashing or leaking memory.
- [ ] No secrets are written to logs or error responses.
