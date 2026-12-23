# Base Features

## Project Structure

- `web/` — the web project, implemented with Bun.
- `app/` — the application, implemented in D.
- `release/` — build artifacts:
  - `release/web/` — release build of the web project.
  - `release/app/` — release build of the D app.

## Build Process

- `build.bat` automatically builds the release versions of both the web project and the app.
- The web build output is placed in `release/web/`.
- The app build output is placed in `release/app/`.
- The app must be compiled in D's `betterC` mode (`-betterC`).

## Overview

The system lets users call a public web deployment as an OpenAI-compatible or Anthropic-compatible API while the actual AI API runs locally or at another reachable address.

The web project accepts public API requests and can serve multiple connected D console apps at the same time. Each connected app instance uses a different `REQUEST_TOKEN`. An incoming request is routed to the app instance whose `REQUEST_TOKEN` matches the caller's bearer token. The selected app forwards the request to its configured local API at `LOCAL_URL`, adding `Authorization: Bearer <LOCAL_TOKEN>` and streams the response back through the web project to the caller.

## Core Features

### 1. WebSocket Connection and App Registration

- The web project exposes a WebSocket endpoint.
- Multiple app instances can connect to the web project at the same time.
- Each app connects using the configured `URL`.
- Both sides must use the same `CONNECTION_KEY`:
  - The web project reads it from its environment variables.
  - The app reads it from `config.ini`.
- A connection is accepted only when the keys match. Connections with a missing or incorrect key are rejected.
- Each app instance uses its own `REQUEST_TOKEN` and registers it with the web project when connecting. The web project keeps track of which active WebSocket connection belongs to each `REQUEST_TOKEN`.
- Connected app instances must use different `REQUEST_TOKEN` values so every token identifies exactly one app instance.

### 2. Token-Based Request Routing

- An incoming API request must include an `Authorization: Bearer <token>` header matching the `REQUEST_TOKEN` of a connected app instance.
- When a request arrives, the web project checks which connected app instance has a matching `REQUEST_TOKEN`.
- If a matching app instance exists, the web project forwards the request only to that instance.
- If no connected app instance matches the token, including when the bearer token is missing, the web project rejects the request and does not forward it to any app.

### 3. Request Relay and Response Streaming

- The web project accepts incoming OpenAI-compatible or Anthropic-compatible API requests.
- For each accepted request, the web project forwards it to the selected app through that app's WebSocket connection.
- The app automatically creates the corresponding upstream request to `LOCAL_URL` with `Authorization: Bearer <LOCAL_TOKEN>`.
- The API at `LOCAL_URL` is expected to be OpenAI-compatible or Anthropic-compatible.
- As the local API responds, the app streams the response data back to the web project over WebSocket.
- The web project streams that response to the original caller, preserving the streaming behavior of the selected API.

### 4. Console App and Configuration

- The app is a console-only application.
- It loads its configuration from `config.ini`.
- When the app is launched by double-clicking its executable and `config.ini` does not exist, it automatically creates a new `config.ini` and then exits.

| Field | Required | Description |
| --- | --- | --- |
| `URL` | Yes | Public address of the web project deployed on Vercel. The app uses this address to connect to the web project's WebSocket endpoint. |
| `CONNECTION_KEY` | Yes | Shared key used for the WebSocket connection. It must match the `CONNECTION_KEY` in the web project's environment. |
| `REQUEST_TOKEN` | Yes | Bearer token that identifies and authorizes requests for this app instance. It must be different for each app instance. The web project routes a request to this instance only when the caller's bearer token matches this value. |
| `LOCAL_URL` | Yes | Address of the OpenAI-compatible or Anthropic-compatible AI API. It may be a localhost address or another reachable address. |
| `LOCAL_TOKEN` | Yes | Sent as `Authorization: Bearer <LOCAL_TOKEN>` on every upstream request to `LOCAL_URL`. |

Example `config.ini`:

```ini
URL=https://your-web-project.vercel.app
CONNECTION_KEY=replace-with-a-shared-secret
REQUEST_TOKEN=replace-with-a-unique-request-token
LOCAL_URL=http://localhost:8080
LOCAL_TOKEN=replace-with-local-token
```

### 5. End-to-End Flow

1. One or more app instances start, read their `config.ini`, and connect to the web project at `URL` over WebSocket. If the app is launched by double-clicking and `config.ini` is missing, it creates a new `config.ini` and exits instead of connecting.
2. The web project verifies that each app's `CONNECTION_KEY` matches its own environment value.
3. Each accepted app registers its `REQUEST_TOKEN`, which is different for each connected app instance and maps to that instance's WebSocket connection.
4. A user sends an OpenAI-compatible or Anthropic-compatible request with a bearer token to the public web URL.
5. The web project finds the connected app instance whose `REQUEST_TOKEN` matches the bearer token.
6. If no instance matches, the request is rejected. If an instance matches, the web project forwards the request to that app over WebSocket.
7. The app constructs the upstream request target as `LOCAL_URL` and sends the request there with `Authorization: Bearer <LOCAL_TOKEN>`.
8. The app streams the local API's response back to the web project over WebSocket.
9. The web project streams the response to the user.

## Goal

Users access the public Vercel URL of the web project as if it were an OpenAI-compatible or Anthropic-compatible API. The web project transparently routes each request to the correct running app instance based on the request's bearer token, and multiple app instances with different `REQUEST_TOKEN` values can be connected at once. The selected app sends the request to `LOCAL_URL` (with `Bearer LOCAL_TOKEN`) and streams the result back through the web project to the user.
