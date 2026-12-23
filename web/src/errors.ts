// Consistent JSON error responses with safe HTTP status mapping.

export interface JsonErrorBody {
  error: {
    type: string;
    code: string;
    message: string;
  };
}

export function jsonErrorBody(type: string, code: string, message: string): JsonErrorBody {
  return { error: { type, code, message } };
}

const JSON_HEADERS = { "content-type": "application/json; charset=utf-8" };

export function jsonErrorResponse(status: number, type: string, code: string, message: string): Response {
  return new Response(JSON.stringify(jsonErrorBody(type, code, message)), {
    status,
    headers: JSON_HEADERS,
  });
}

// Convenience builders for the common conditions in the plan.
export const Errors = {
  authentication: (code = "invalid_request_token", message = "Missing or invalid bearer token") =>
    jsonErrorResponse(401, "authentication_error", code, message),
  badRequest: (code = "invalid_request", message = "Malformed request") =>
    jsonErrorResponse(400, "invalid_request_error", code, message),
  payloadTooLarge: (message = "Request body too large") =>
    jsonErrorResponse(413, "invalid_request_error", "request_too_large", message),
  overloaded: (message = "The proxy is overloaded, please retry") =>
    jsonErrorResponse(503, "api_error", "overloaded", message),
  appDisconnected: (message = "Selected app disconnected") =>
    jsonErrorResponse(502, "api_error", "app_disconnected", message),
  headerTimeout: (message = "Timed out waiting for upstream response headers") =>
    jsonErrorResponse(504, "api_error", "response_header_timeout", message),
  upstream: (message = "Upstream error") => jsonErrorResponse(502, "api_error", "upstream_error", message),
};

/**
 * Map an app-reported response_error status to a safe HTTP status.
 * Only 400, 413, 502, 503, 504 are permitted; anything else becomes 502.
 */
export function safeErrorStatus(status: number): number {
  const allowed = new Set([400, 413, 502, 503, 504]);
  return allowed.has(status) ? status : 502;
}
