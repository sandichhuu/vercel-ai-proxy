// Upstream HTTP relay via WinHTTP: builds the request target as
// LOCAL_URL + path + query, sends the buffered body, streams
// the response back as binary WebSocket frames. betterC only: error codes, no
// exceptions, no GC.

module upstream;

import buffers;
import protocol;
import relay;
import sync;
import win32_defs;
import winhttp_defs;

void logUpstreamWin32Error(const(char)* prefix, DWORD error) {
    char[16] digits;
    int pos = 16;
    if (error == 0) { digits[--pos] = '0'; }
    else {
        while (error > 0 && pos > 0) {
            digits[--pos] = cast(char)('0' + (error % 10));
            error /= 10;
        }
    }
    errStr(prefix, cstrlen(prefix));
    errStr(digits.ptr + pos, 16 - cast(size_t) pos);
    errLine("");
}
import core.stdc.stdlib : free;
import core.stdc.string : memcpy, memset;

// Cancellation note: cancel is flag-based. The worker checks the flag before
// and after each blocking WinHTTP call; the per-request receive timeout bounds
// how long a cancel can take to be observed. Handles are closed only by the
// worker that owns them.

// Bounded upstream timeouts (resolve, connect, send, receive).
enum int UPSTREAM_RESOLVE_TIMEOUT_MS = 10000;
enum int UPSTREAM_CONNECT_TIMEOUT_MS = 10000;
enum int UPSTREAM_SEND_TIMEOUT_MS = 30000;
enum int UPSTREAM_RECEIVE_TIMEOUT_MS = 20000;

__gshared HINTERNET g_upstreamSession;

bool upstreamInit() {
    ushort* agentW = utf8ToWide("vercel-ai-proxy-app/1.0", 23, null);
    if (agentW is null) return false;
    g_upstreamSession = WinHttpOpen(agentW,
        WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, null, null, 0);
    free(agentW);
    if (g_upstreamSession is null) return false;
    WinHttpSetTimeouts(g_upstreamSession, UPSTREAM_RESOLVE_TIMEOUT_MS,
        UPSTREAM_CONNECT_TIMEOUT_MS, UPSTREAM_SEND_TIMEOUT_MS, UPSTREAM_RECEIVE_TIMEOUT_MS);
    return true;
}

void upstreamShutdown() {
    if (g_upstreamSession !is null) {
        WinHttpCloseHandle(g_upstreamSession);
        g_upstreamSession = null;
    }
}

// ---------- Header filtering ----------

bool isHopByHopHeader(const(char)* name, size_t len) {
    struct Entry { const(char)* n; size_t len; }
    static immutable Entry[9] entries = [
        {"connection", 10},
        {"keep-alive", 10},
        {"proxy-authenticate", 19},
        {"proxy-authorization", 19},
        {"proxy-connection", 16},
        {"te", 2},
        {"trailer", 7},
        {"transfer-encoding", 17},
        {"upgrade", 7},
    ];
    for (size_t i = 0; i < entries.length; i++) {
        if (asciiEqualIgnoreCase(name, len, entries[i].n, entries[i].len)) return true;
    }
    return false;
}

bool headerHasForbiddenChars(const(char)* s, size_t len) {
    for (size_t i = 0; i < len; i++) {
        ubyte c = cast(ubyte) s[i];
        if (c == '\r' || c == '\n' || c == 0) return true;
    }
    return false;
}

// Store filtered [name, value] pairs into the job's arena.
// Skips hop-by-hop headers plus host and content-length (framing is rebuilt).
bool jobStoreHeaders(Job* job, Str name, Str value) {
    if (name.len == 0) return false;
    if (headerHasForbiddenChars(name.ptr, name.len)) return false;
    if (headerHasForbiddenChars(value.ptr, value.len)) return false;
    if (asciiEqualIgnoreCase(name.ptr, name.len, "host", 4)) return true; // skip silently
    if (asciiEqualIgnoreCase(name.ptr, name.len, "content-length", 14)) return true;
    if (asciiEqualIgnoreCase(name.ptr, name.len, "authorization", 13)) return true; // replaced by LOCAL_TOKEN bearer
    if (isHopByHopHeader(name.ptr, name.len)) return true;
    if (job.headerCount >= MAX_HEADER_COUNT) return false;
    size_t off = job.headerArena.len;
    if (!job.headerArena.append(name.ptr, name.len)) return false;
    if (!job.headerArena.appendByte(0)) return false;
    if (!job.headerArena.append(value.ptr, value.len)) return false;
    if (!job.headerArena.appendByte(0)) return false;
    job.headers[job.headerCount].name = strOf(cast(const(char)*)(job.headerArena.data + off), name.len);
    job.headers[job.headerCount].value = strOf(cast(const(char)*)(job.headerArena.data + off + name.len + 1), value.len);
    job.headerCount++;
    return true;
}

// ---------- Wide helpers ----------

// Convert a UTF-8 Str to a malloc'd wide string. Caller frees.
ushort* toWideTemp(Str s) {
    return utf8ToWide(s.ptr, s.len, null);
}

// ---------- Worker entry ----------

extern(Windows) uint workerThreadMain(void* arg) {
    AppContext* ctx = cast(AppContext*) arg;
    ubyte[32768] readBuf; // 32 KiB upstream read buffer, per worker thread

    while (true) {
        Job* job = jobPopReady(ctx);
        if (job is null) break; // pool stopping

        ctx.jobMutex.lock();
        if (job.state == JobState.J_READY) job.state = JobState.J_EXECUTING;
        ctx.jobMutex.unlock();

        bool skip = job.cancel;
        if (skip) {
            finishCanceled(ctx, job);
            continue;
        }

        if (!connIsReady(appConnection(ctx))) {
            // Connection dropped while the job was queued.
            jobUnregister(ctx, job);
            jobRelease(job);
            continue;
        }

        executeUpstream(ctx, job, readBuf.ptr);
    }
    return 0;
}

void finishCanceled(AppContext* ctx, Job* job) {
    sendResponseEndCanceled(ctx, job);
    jobUnregister(ctx, job);
    jobRelease(job);
}

void finishWithError(AppContext* ctx, Job* job, int status, const(char)* code, const(char)* message) {
    errStr("LOCAL request failed: status=", 29);
    char[4] statusBuf;
    int pos = 4;
    int value = status;
    do { statusBuf[--pos] = cast(char)('0' + (value % 10)); value /= 10; } while (value > 0 && pos > 0);
    errStr(statusBuf.ptr + pos, 4 - cast(size_t) pos);
    errStr(", code=", 7);
    errStr(code, cstrlen(code));
    errLine("");
    sendResponseError(ctx, job, status, code, message);
    jobUnregister(ctx, job);
    jobRelease(job);
}

void finishComplete(AppContext* ctx, Job* job, bool canceled) {
    void* c = appConnection(ctx);
    if (c !is null && connIsReady(c)) {
        OutQueue* q = cast(OutQueue*) connOutQueue(c);
        if (q !is null) {
            ByteBuffer b;
            b.init();
            if (buildResponseEndMessage(&b, job.idHex.ptr, canceled)) {
                // Keep the end marker behind every body chunk.
                bool queued = q.pushOrdered(b.data, b.len);
                b.freeBuffer();
                errLine(queued ? "LOCAL response_end queued" : "LOCAL response_end queue failed");
                errStr("id=", 3);
                errStr(job.idHex.ptr, REQUEST_ID_HEX_CHARS);
                errLine("");
            } else {
                b.freeBuffer();
            }
        }
    }
    jobUnregister(ctx, job);
    jobRelease(job);
}

// Map a WinHTTP error to a safe response_error status/code.
void mapWinHttpError(DWORD err, int* status, const(char)** code) {
    if (err == ERROR_WINHTTP_TIMEOUT) {
        *status = 504;
        *code = "upstream_timeout";
    } else {
        *status = 502;
        *code = "upstream_unreachable";
    }
}

void executeUpstream(AppContext* ctx, Job* job, ubyte* readBuf) {
    // 1. Build the target URL: LOCAL_URL + path + query.
    ByteBuffer target;
    target.init();
    bool ok = target.append(cast(const(void)*) ctx.localBase.data, ctx.localBase.len)
        && target.appendStr(job.path)
        && target.appendStr(job.query);
    if (!ok) {
        target.freeBuffer();
        finishWithError(ctx, job, 503, "out_of_memory", "Could not build the upstream request.");
        return;
    }


    ParsedUrl url;
    if (!parseHttpUrl(cast(const(char)*) target.data, target.len, &url)) {
        target.freeBuffer();
        finishWithError(ctx, job, 502, "invalid_local_url", "LOCAL_URL is not a valid http(s) URL.");
        return;
    }

    errStr("LOCAL request started: ", 23);
    errStr(job.methodBuf.ptr, job.methodLen);
    errStr(" ", 1);
    errStr(cast(const(char)*) target.data, target.len);
    errLine("");

    // 2. Wide strings for WinHTTP.
    ushort* methodW = utf8ToWide(job.methodBuf.ptr, job.methodLen, null);
    ushort* hostW = utf8ToWide(url.host, url.hostLen, null);
    // Object name = path + query relative to the host.
    ByteBuffer objectName;
    objectName.init();
    bool objOk = objectName.append(url.path, url.pathLen)
        && objectName.append(url.query, url.queryLen);
    ushort* objectW = objOk ? utf8ToWide(cast(const(char)*) objectName.data, objectName.len, null) : null;
    target.freeBuffer();

    if (methodW is null || hostW is null || objectW is null) {
        if (methodW !is null) free(methodW);
        if (hostW !is null) free(hostW);
        if (objectW !is null) free(objectW);
        objectName.freeBuffer();
        finishWithError(ctx, job, 503, "out_of_memory", "Could not prepare the upstream request.");
        return;
    }

    // 3. Open the request.
    HINTERNET hConnect = WinHttpConnect(g_upstreamSession, hostW, url.port, 0);
    HINTERNET hRequest = null;
    ushort* headersW = null;
    size_t headersWLen = 0;

    if (hConnect is null) {
        DWORD err = GetLastError();
        int status; const(char)* code;
        mapWinHttpError(err, &status, &code);
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        finishWithError(ctx, job, status, code, "Could not connect to the local API.");
        return;
    }

    DWORD flags = url.secure ? WINHTTP_FLAG_SECURE : 0;
    hRequest = WinHttpOpenRequest(hConnect, methodW, objectW, null, null, null, flags);
    if (hRequest is null) {
        DWORD err = GetLastError();
        int status; const(char)* code;
        mapWinHttpError(err, &status, &code);
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        finishWithError(ctx, job, status, code, "Could not create the upstream request.");
        return;
    }

    DWORD redirectNever = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    WinHttpSetOption(hRequest, WINHTTP_OPTION_REDIRECT_POLICY, &redirectNever, DWORD.sizeof);
    WinHttpSetTimeouts(hRequest, UPSTREAM_RESOLVE_TIMEOUT_MS, UPSTREAM_CONNECT_TIMEOUT_MS,
        UPSTREAM_SEND_TIMEOUT_MS, UPSTREAM_RECEIVE_TIMEOUT_MS);

    // 4. Add filtered end-to-end headers.
    if (!addJobHeaders(job, ctx.cfgLocalToken, hRequest, &headersW, &headersWLen)) {
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        finishWithError(ctx, job, 503, "out_of_memory", "Could not build upstream headers.");
        return;
    }

    // 5. Send the request with the exact buffered body.
    bool bodyOk = true;
    if (job.body.len > 0xFFFFFFFF) bodyOk = false;
    if (bodyOk) {
        if (!WinHttpSendRequest(hRequest, null, 0, cast(void*) job.body.data,
                cast(DWORD) job.body.len, cast(DWORD) job.body.len, 0)) {
            bodyOk = false;
        }
    }
    if (bodyOk && job.cancel) {
        finishCanceled(ctx, job);
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        return;
    }
    if (!bodyOk) {
        DWORD err = GetLastError();
        int status; const(char)* code;
        mapWinHttpError(err, &status, &code);
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        finishWithError(ctx, job, status, code, "Could not send the request to the local API.");
        return;
    }

    // 6. Receive final response headers.
    if (!WinHttpReceiveResponse(hRequest, null)) {
        DWORD err = GetLastError();
        int status; const(char)* code;
        mapWinHttpError(err, &status, &code);
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        finishWithError(ctx, job, status, code, "The local API did not return a response.");
        return;
    }
    if (job.cancel) {
        finishCanceled(ctx, job);
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        return;
    }

    // 7. Query status, status text, and raw headers.
    DWORD status = 0;
    DWORD size = DWORD.sizeof;
    if (!WinHttpQueryHeaders(hRequest, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            null, &status, &size, null) || status < 100 || status > 599) {
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        finishWithError(ctx, job, 502, "upstream_unreachable", "The local API returned an invalid status.");
        return;
    }

    char* statusText = queryStatusText(hRequest);
    char* rawHeaders = queryRawHeaders(hRequest);
    if (statusText is null || rawHeaders is null) {
        if (statusText !is null) free(statusText);
        if (rawHeaders !is null) free(rawHeaders);
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        finishWithError(ctx, job, 503, "out_of_memory", "Could not read the upstream response headers.");
        return;
    }

    // 8. Build and send response_start.
    ByteBuffer startMsg;
    startMsg.init();
    bool built = buildResponseStartMessage(&startMsg, job.idHex.ptr, cast(int) status, statusText, rawHeaders);
    free(statusText);
    free(rawHeaders);
    if (!built) {
        startMsg.freeBuffer();
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        finishWithError(ctx, job, 503, "out_of_memory", "Could not serialize the upstream response headers.");
        return;
    }
    if (!sendControlJson(ctx, &startMsg)) {
        // startMsg was consumed/freed by sendControlJson on failure paths too.
        cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
        // Connection is not ready: drop the job silently.
        jobUnregister(ctx, job);
        jobRelease(job);
        return;
    }
    errStr("LOCAL response headers queued: ", "LOCAL response headers queued: ".length);
    // Status is already validated to the HTTP range above.
    errStr("status=", 7);
    char[4] statusBuf;
    int statusPos = 4;
    int statusValue = cast(int) status;
    do { statusBuf[--statusPos] = cast(char)('0' + (statusValue % 10)); statusValue /= 10; } while (statusValue > 0 && statusPos > 0);
    errStr(statusBuf.ptr + statusPos, 4 - cast(size_t) statusPos);
    errLine("");
    job.responseStarted = true;

    // 9. Stream the response body in <=32 KiB chunks as binary frames.
    streamResponseBody(ctx, job, hRequest, readBuf);

    // 10. Release everything the worker owns.
    cleanup(hRequest, hConnect, methodW, hostW, objectW, headersW, &objectName);
}

void cleanup(HINTERNET hRequest, HINTERNET hConnect, ushort* methodW, ushort* hostW,
             ushort* objectW, ushort* headersW, ByteBuffer* objectName) {
    if (hRequest !is null) WinHttpCloseHandle(hRequest);
    if (hConnect !is null) WinHttpCloseHandle(hConnect);
    if (methodW !is null) free(methodW);
    if (hostW !is null) free(hostW);
    if (objectW !is null) free(objectW);
    if (headersW !is null) free(headersW);
    objectName.freeBuffer();
}

// Serialize the job's header list as wide "Name: value\r\n" text for
// WinHttpAddRequestHeaders. Returns a malloc'd buffer; caller frees.
bool addJobHeaders(Job* job, Str localToken, HINTERNET hRequest, ushort** outHeaders, size_t* outLen) {
    ByteBuffer utf8;
    utf8.init();
    bool ok = true;
    for (size_t i = 0; i < job.headerCount && ok; i++) {
        HeaderPairD* h = &job.headers[i];
        ok = utf8.appendStr(h.name)
            && utf8.appendC(": ")
            && utf8.appendStr(h.value)
            && utf8.appendC("\r\n");
    }
    // LOCAL_TOKEN is always sent as the Bearer credential to the local API.
    ok = ok && utf8.appendC("Authorization: Bearer ") && utf8.appendStr(localToken)
        && utf8.appendC("\r\n");
    if (!ok) {
        utf8.freeBuffer();
        return false;
    }
    ushort* w = utf8ToWide(cast(const(char)*) utf8.data, utf8.len, outLen);
    utf8.freeBuffer();
    if (w is null) return false;
    // This is a fresh request, so ADD is sufficient. Passing REPLACE for a
    // header that does not exist can return ERROR_INVALID_PARAMETER (87).
    BOOL added = WinHttpAddRequestHeaders(hRequest, w, cast(DWORD) -1,
        WINHTTP_ADDREQ_FLAG_ADD);
    if (!added) {
        logUpstreamWin32Error("WinHttpAddRequestHeaders failed (Win32 error ", GetLastError());
        free(w);
        return false;
    }
    *outHeaders = w;
    return true;
}

char* queryStatusText(HINTERNET hRequest) {
    DWORD size = 0;
    WinHttpQueryHeaders(hRequest, WINHTTP_QUERY_STATUS_TEXT, null, null, &size, null);
    if (size == 0) return dupCString("", 0, null);
    ushort* wbuf = cast(ushort*) xmalloc(size);
    if (wbuf is null) return null;
    if (!WinHttpQueryHeaders(hRequest, WINHTTP_QUERY_STATUS_TEXT, null, wbuf, &size, null)) {
        free(wbuf);
        return dupCString("", 0, null);
    }
    size_t wchars = size / 2;
    char* utf8 = wideToUtf8(wbuf, wchars, null);
    free(wbuf);
    return utf8;
}

char* queryRawHeaders(HINTERNET hRequest) {
    DWORD size = 0;
    WinHttpQueryHeaders(hRequest, WINHTTP_QUERY_RAW_HEADERS_CRLF, null, null, &size, null);
    if (size == 0) return null;
    ushort* wbuf = cast(ushort*) xmalloc(size);
    if (wbuf is null) return null;
    if (!WinHttpQueryHeaders(hRequest, WINHTTP_QUERY_RAW_HEADERS_CRLF, null, wbuf, &size, null)) {
        free(wbuf);
        return null;
    }
    size_t wchars = size / 2;
    char* utf8 = wideToUtf8(wbuf, wchars, null);
    free(wbuf);
    return utf8;
}

// Parse the raw CRLF header block (first line = status line) into pairs and
// emit a response_start JSON message.
bool buildResponseStartMessage(ByteBuffer* out_, const(char)* idHex, int status,
                               const(char)* statusText, const(char)* rawHeaders) {
    out_.clear();
    if (!out_.appendC("{\"type\":\"response_start\",\"id\":\"")) return false;
    if (!out_.append(idHex, REQUEST_ID_HEX_CHARS)) return false;
    if (!out_.appendC("\",\"status\":")) return false;
    if (!jsonAppendInt(out_, status)) return false;
    if (!out_.appendC(",\"statusText\":")) return false;
    if (!jsonAppendEscapedC(out_, statusText is null ? "" : statusText)) return false;
    if (!out_.appendC(",\"headers\":[")) return false;

    bool first = true;
    const(char)* p = rawHeaders;
    bool firstLine = true;
    while (p !is null && *p != '\0') {
        const(char)* eol = p;
        while (*eol != '\0' && *eol != '\n') eol++;
        const(char)* lineEnd = eol;
        if (lineEnd > p && lineEnd[-1] == '\r') lineEnd--;
        size_t lineLen = cast(size_t)(lineEnd - p);

        if (!firstLine) {
            const(char)* colon = p;
            while (colon < lineEnd && *colon != ':') colon++;
            if (colon < lineEnd) {
                const(char)* name = p;
                size_t nameLen = cast(size_t)(colon - p);
                const(char)* value = colon + 1;
                size_t valueLen = cast(size_t)(lineEnd - value);
                // Trim optional leading space from the value.
                while (valueLen > 0 && value[0] == ' ') { value++; valueLen--; }
                bool skip = nameLen == 0
                    || asciiEqualIgnoreCase(name, nameLen, "content-length", 14)
                    || isHopByHopHeader(name, nameLen);
                if (!skip) {
                    if (!first && !out_.appendByte(',')) return false;
                    if (!out_.appendC("[")) return false;
                    if (!jsonAppendEscaped(out_, name, nameLen)) return false;
                    if (!out_.appendByte(',')) return false;
                    if (!jsonAppendEscaped(out_, value, valueLen)) return false;
                    if (!out_.appendByte(']')) return false;
                    first = false;
                }
            }
        }
        firstLine = false;
        if (*eol == '\0') break;
        p = eol + 1;
    }
    if (!out_.appendC("]}")) return false;
    return true;
}

// Read the upstream body and push binary frames through the writer queue.
void streamResponseBody(AppContext* ctx, Job* job, HINTERNET hRequest, ubyte* readBuf) {
    while (true) {
        if (job.cancel) {
            finishCanceled(ctx, job);
            return;
        }
        DWORD available = 0;
        if (!WinHttpQueryDataAvailable(hRequest, &available)) {
            DWORD err = GetLastError();
            if (job.cancel) { finishCanceled(ctx, job); return; }
            if (err == ERROR_WINHTTP_OPERATION_CANCELLED) { finishCanceled(ctx, job); return; }
            finishWithError(ctx, job, 502, "upstream_unreachable", "Could not read from the local API.");
            return;
        }
        if (available == 0) break; // complete

        DWORD chunk = available;
        if (chunk > 32768) chunk = 32768;
        DWORD got = 0;
        if (!WinHttpReadData(hRequest, readBuf, chunk, &got)) {
            DWORD err = GetLastError();
            if (job.cancel || err == ERROR_WINHTTP_OPERATION_CANCELLED) { finishCanceled(ctx, job); return; }
            finishWithError(ctx, job, 502, "upstream_unreachable", "Could not read from the local API.");
            return;
        }
        if (got == 0) break;

        void* c = appConnection(ctx);
        if (c is null || !connIsReady(c)) {
            // Connection gone: drop the job without further frames.
            jobUnregister(ctx, job);
            jobRelease(job);
            return;
        }
        OutQueue* q = cast(OutQueue*) connOutQueue(c);
        if (q is null) {
            jobUnregister(ctx, job);
            jobRelease(job);
            return;
        }
        if (!q.pushOrdered(readBuf, got, job.id.ptr)) {
            // Queue closed: connection is going away.
            jobUnregister(ctx, job);
            jobRelease(job);
            return;
        }
        errStr("LOCAL response body queued: bytes=", "LOCAL response body queued: bytes=".length);
        char[16] chunkBuf;
        int chunkPos = 16;
        size_t chunkValue = got;
        do { chunkBuf[--chunkPos] = cast(char)('0' + (chunkValue % 10)); chunkValue /= 10; } while (chunkValue > 0 && chunkPos > 0);
        errStr(chunkBuf.ptr + chunkPos, 16 - cast(size_t) chunkPos);
        errLine("");
    }
    finishComplete(ctx, job, job.cancel);
}
