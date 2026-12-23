// Minimal WinHTTP API bindings (WebSocket + HTTP) for betterC.

module winhttp_defs;

pragma(lib, "winhttp.lib");

import win32_defs;

alias HINTERNET = void*;
alias INTERNET_PORT = ushort;
alias DWORD_PTR = size_t;

enum ushort WINHTTP_DEFAULT_HTTP_PORT = 80;
enum ushort WINHTTP_DEFAULT_HTTPS_PORT = 443;

enum DWORD WINHTTP_ACCESS_TYPE_DEFAULT_PROXY = 0;
enum DWORD WINHTTP_ACCESS_TYPE_NO_PROXY = 1;
enum DWORD WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY = 4;

enum DWORD WINHTTP_FLAG_SECURE = 0x00800000;

enum DWORD WINHTTP_OPTION_REDIRECT_POLICY = 88;
enum DWORD WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET = 114;
enum DWORD WINHTTP_OPTION_REDIRECT_POLICY_NEVER = 0;

enum DWORD WINHTTP_QUERY_STATUS_CODE = 19;
enum DWORD WINHTTP_QUERY_STATUS_TEXT = 20;
enum DWORD WINHTTP_QUERY_RAW_HEADERS_CRLF = 22;
enum DWORD WINHTTP_QUERY_FLAG_NUMBER = 0x20000000;

enum DWORD WINHTTP_ADDREQ_FLAG_ADD = 0x20000000;
enum DWORD WINHTTP_ADDREQ_FLAG_REPLACE = 0x80000000;

enum DWORD ERROR_WINHTTP_TIMEOUT = 12002;
enum DWORD ERROR_WINHTTP_INVALID_URL = 12005;
enum DWORD ERROR_WINHTTP_UNRECOGNIZED_SCHEME = 12006;
enum DWORD ERROR_WINHTTP_NAME_NOT_RESOLVED = 12007;
enum DWORD ERROR_WINHTTP_OPERATION_CANCELLED = 12017;
enum DWORD ERROR_WINHTTP_CANNOT_CONNECT = 12029;
enum DWORD ERROR_WINHTTP_CONNECTION_ERROR = 12030;
enum DWORD ERROR_WINHTTP_CLIENT_AUTH_CERT_NEEDED = 12044;
enum DWORD ERROR_WINHTTP_INVALID_SERVER_RESPONSE = 12152;
enum DWORD ERROR_WINHTTP_SECURE_FAILURE = 12175;

// WINHTTP_WEB_SOCKET_BUFFER_TYPE values (winhttp.h):
// BINARY_MESSAGE=0, BINARY_FRAGMENT=1, UTF8_FRAGMENT=2, UTF8_MESSAGE=3, CLOSE=4.
enum uint WS_BINARY_MESSAGE = 0;
enum uint WS_BINARY_FRAGMENT = 1;
enum uint WS_UTF8_FRAGMENT = 2;
enum uint WS_UTF8_MESSAGE = 3;
enum uint WS_CLOSE = 4;

enum ushort WS_CLOSE_NORMAL = 1000;
enum ushort WS_CLOSE_GOING_AWAY = 1001;
enum ushort WS_CLOSE_PROTOCOL_ERROR = 1002;
enum ushort WS_CLOSE_ABNORMAL = 1006;
enum ushort WS_CLOSE_TOO_BIG = 1009;

extern(Windows) {
    HINTERNET WinHttpOpen(LPCWSTR pszAgentW, DWORD dwAccessType, LPCWSTR pszProxyW,
                          LPCWSTR pszProxyBypassW, DWORD dwFlags);
    BOOL WinHttpCloseHandle(HINTERNET hInternet);
    HINTERNET WinHttpConnect(HINTERNET hSession, LPCWSTR pswzServerName,
                             INTERNET_PORT nServerPort, DWORD dwReserved);
    HINTERNET WinHttpOpenRequest(HINTERNET hConnect, LPCWSTR pwszVerb, LPCWSTR pwszObjectName,
                                 LPCWSTR pwszVersion, LPCWSTR pwszReferrer,
                                 LPCWSTR* ppwszAcceptTypes, DWORD dwFlags);
    BOOL WinHttpSetOption(HINTERNET hInternet, DWORD dwOption, void* lpBuffer, DWORD dwBufferLength);
    BOOL WinHttpSetTimeouts(HINTERNET hInternet, int nResolveTimeout, int nConnectTimeout,
                            int nSendTimeout, int nReceiveTimeout);
    BOOL WinHttpAddRequestHeaders(HINTERNET hRequest, LPCWSTR lpszHeaders, DWORD dwHeadersLength,
                                  DWORD dwModifiers);
    BOOL WinHttpSendRequest(HINTERNET hRequest, LPCWSTR lpszHeaders, DWORD dwHeadersLength,
                            void* lpOptional, DWORD dwOptionalLength, DWORD dwTotalLength,
                            DWORD_PTR dwContext);
    BOOL WinHttpReceiveResponse(HINTERNET hRequest, void* lpReserved);
    BOOL WinHttpQueryHeaders(HINTERNET hRequest, DWORD dwInfoLevel, LPCWSTR pwszName,
                             void* lpBuffer, DWORD* lpdwBufferLength, DWORD* lpdwIndex);
    BOOL WinHttpQueryDataAvailable(HINTERNET hRequest, DWORD* lpdwNumberOfBytesAvailable);
    BOOL WinHttpReadData(HINTERNET hRequest, void* lpBuffer, DWORD dwNumberOfBytesToRead,
                         DWORD* lpdwNumberOfBytesRead);

    HINTERNET WinHttpWebSocketCompleteUpgrade(HINTERNET hRequest, DWORD_PTR pContext);
    DWORD WinHttpWebSocketSend(HINTERNET hWebSocket, uint eBufferType, void* pvBuffer,
                               DWORD dwBufferLength);
    DWORD WinHttpWebSocketReceive(HINTERNET hWebSocket, void* pvBuffer, DWORD dwBufferLength,
                                  DWORD* pdwBytesRead, uint* peBufferType);
    DWORD WinHttpWebSocketQueryCloseStatus(HINTERNET hWebSocket, ushort* pusStatus,
                                           void* pvReason, DWORD dwReasonLength,
                                           DWORD* pdwReasonLengthConsumed);
    DWORD WinHttpWebSocketShutdown(HINTERNET hWebSocket, ushort usStatus, void* pvReason,
                                   DWORD dwReasonLength);
    DWORD WinHttpWebSocketClose(HINTERNET hWebSocket, ushort usStatus, void* pvReason,
                                DWORD dwReasonLength);
}
