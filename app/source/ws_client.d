// WinHTTP WebSocket client: connect, register, reader/writer threads,
// heartbeat handling, close-code reporting, and per-connection teardown.
// betterC only: no GC, no exceptions.

module ws_client;

import buffers;
import config;
import protocol;
import relay;
import sync;
import upstream;
import win32_defs;
import winhttp_defs;
import core.stdc.stdlib : free;
import core.stdc.string : memset, memcpy;

// Session-level WebSocket timeouts. The receive timeout doubles as the reader
// wakeup interval so the loop can notice shutdown, cancellation, and a silent
// peer without any cross-thread handle closing.
enum int WS_RESOLVE_TIMEOUT_MS = 10000;
enum int WS_CONNECT_TIMEOUT_MS = 10000;
enum int WS_SEND_TIMEOUT_MS = 30000;
enum int WS_RECEIVE_TIMEOUT_MS = 5000;

enum size_t WS_RECV_BUF_CAP = MAX_CONTROL_MESSAGE_BYTES; // covers fragments

enum ConnCloseKind : int {
    CLOSE_NONE = 0,
    CLOSE_TRANSPORT = 1,  // network error or timeout
    CLOSE_SERVER = 2,     // server sent a close frame
}

struct WsConnection {
    AppContext* ctx;
    HINTERNET hSession;
    HINTERNET hConnect;
    HINTERNET hRequest;
    HINTERNET hWebSocket;

    OutQueue queue;

    // Guarded by stateMutex.
    Mutex stateMutex;
    bool ready;         // registered with the web project
    bool dead;          // reader or writer observed a failure
    bool readerDone;
    bool writerDone;

    HANDLE readerThread;
    HANDLE writerThread;

    // Result of the attempt, written before connDoneEvent is set.
    ConnCloseKind closeKind;
    ushort closeCode;   // server close code when closeKind == CLOSE_SERVER
    bool wasRegistered;

    // Reader-only state.
    ulong lastSeenMs;
    JsonDoc doc;
    ByteBuffer reasm; // fragment reassembly buffer
}

// Public connection accessors used by relay.d senders.
extern(C) void* connOutQueue(void* conn) {
    if (conn is null) return null;
    WsConnection* c = cast(WsConnection*) conn;
    return &c.queue;
}

extern(C) bool connIsReady(void* conn) {
    if (conn is null) return false;
    WsConnection* c = cast(WsConnection*) conn;
    c.stateMutex.lock();
    bool r = c.ready && !c.dead;
    c.stateMutex.unlock();
    return r;
}

void connMarkDead(void* conn) {
    if (conn is null) return;
    WsConnection* c = cast(WsConnection*) conn;
    c.stateMutex.lock();
    c.dead = true;
    c.stateMutex.unlock();
    c.queue.close();
}

// ---------- URL derivation ----------

// Derive the WebSocket URL from the configured URL: http->ws, https->wss,
// preserve host/port/base path, strip trailing slashes, append /ws/app.
bool deriveWsUrl(Str url, ByteBuffer* out_) {
    out_.clear();
    ParsedUrl u;
    if (!parseHttpUrl(url.ptr, url.len, &u)) return false;

    size_t baseLen = u.pathLen;
    // Strip trailing slashes from the path.
    while (baseLen > 0 && u.path[baseLen - 1] == '/') baseLen--;

    bool ok = true;
    if (u.secure) ok = ok && out_.appendC("wss://");
    else ok = ok && out_.appendC("ws://");
    ok = ok && out_.append(u.host, u.hostLen);
    if (baseLen > 0) {
        ok = ok && out_.appendByte('/');
        ok = ok && out_.append(u.path, baseLen);
    }
    ok = ok && out_.appendC(WS_PATH);
    return ok;
}

// ---------- Connection attempt ----------

void logWinHttpFailure(const(char)* step) {
    errStr("WebSocket ", 10);
    errStr(step, cstrlen(step));
    printUIntErr(" failed (Win32 error ", GetLastError());
}

// Run one full connection lifecycle: connect, register, relay until dead.
// Returns via the connection struct: closeKind/closeCode/wasRegistered.
bool wsRunOnce(AppContext* ctx) {
    WsConnection* c = cast(WsConnection*) xcalloc(WsConnection.sizeof);
    if (c is null) return false;
    c.ctx = ctx;

    bool result = false;
    if (!connSetup(ctx, c)) {
        result = false;
    } else {
        result = connRun(ctx, c);
    }
    publishAttemptResult(ctx, c);
    connTeardown(ctx, c);
    return result;
}

bool connSetup(AppContext* ctx, WsConnection* c) {
    ushort* agentW = utf8ToWide("vercel-ai-proxy-app/1.0", 23, null);
    if (agentW is null) { errLine("WebSocket could not encode user agent."); return false; }
    c.hSession = WinHttpOpen(agentW,
        WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, null, null, 0);
    free(agentW);
    if (c.hSession is null) { logWinHttpFailure("WinHttpOpen"); return false; }
    WinHttpSetTimeouts(c.hSession, WS_RESOLVE_TIMEOUT_MS, WS_CONNECT_TIMEOUT_MS,
        WS_SEND_TIMEOUT_MS, WS_RECEIVE_TIMEOUT_MS);

    // Derive the WS URL.
    ByteBuffer wsUrl;
    wsUrl.init();
    if (!deriveWsUrl(ctx.cfgUrl, &wsUrl)) {
        wsUrl.freeBuffer();
        errLine("WebSocket could not derive URL from config."); return false;
    }
    // The derived URL is ws(s), while parseHttpUrl intentionally accepts only
    // http(s). Reuse the validated HTTP(S) config URL for host/port and build
    // the WebSocket request path from its base path plus WS_PATH.
    ParsedUrl u;
    if (!parseHttpUrl(ctx.cfgUrl.ptr, ctx.cfgUrl.len, &u)) {
        wsUrl.freeBuffer();
        errLine("WebSocket could not parse configured URL."); return false;
    }
    ushort* hostW = utf8ToWide(u.host, u.hostLen, null);
    ByteBuffer objName;
    objName.init();
    size_t baseLen = u.pathLen;
    while (baseLen > 0 && u.path[baseLen - 1] == '/') baseLen--;
    bool objOk = objName.append(u.path, baseLen) && objName.appendC(WS_PATH);
    ushort* objW = objOk ? utf8ToWide(cast(const(char)*) objName.data, objName.len, null) : null;
    wsUrl.freeBuffer();
    objName.freeBuffer();
    if (hostW is null || objW is null) {
        if (hostW !is null) free(hostW);
        if (objW !is null) free(objW);
        errLine("WebSocket could not encode host/path."); return false;
    }

    c.hConnect = WinHttpConnect(c.hSession, hostW, u.port, 0);
    if (c.hConnect is null) {
        free(hostW);
        free(objW);
        logWinHttpFailure("WinHttpConnect"); return false;
    }
    DWORD flags = u.secure ? WINHTTP_FLAG_SECURE : 0;
    c.hRequest = WinHttpOpenRequest(c.hConnect, null, objW, null, null, null, flags);
    free(hostW);
    free(objW);
    if (c.hRequest is null) { logWinHttpFailure("WinHttpOpenRequest"); return false; }

    // WebSocket upgrade is enabled by the option itself; WinHTTP requires a
    // null buffer and zero length for this option (passing DWORD 1 yields
    // ERROR_INVALID_PARAMETER / 87 on Windows).
    if (!WinHttpSetOption(c.hRequest, WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET, null, 0)) {
        logWinHttpFailure("WinHttpSetOption"); return false;
    }
    if (!WinHttpSendRequest(c.hRequest, null, 0, null, 0, 0, 0)) { logWinHttpFailure("WinHttpSendRequest"); return false; }
    if (!WinHttpReceiveResponse(c.hRequest, null)) { logWinHttpFailure("WinHttpReceiveResponse"); return false; }

    DWORD status = 0;
    DWORD size = DWORD.sizeof;
    if (!WinHttpQueryHeaders(c.hRequest, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            null, &status, &size, null)) { logWinHttpFailure("WinHttpQueryHeaders"); return false; }
    if (status != 101) { errStr("WebSocket upgrade returned HTTP status ", 35); printUIntErr("", status); return false; }

    c.hWebSocket = WinHttpWebSocketCompleteUpgrade(c.hRequest, 0);
    if (c.hWebSocket is null) { logWinHttpFailure("WinHttpWebSocketCompleteUpgrade"); return false; }

    c.queue.init();
    c.stateMutex.init();
    ResetEvent(ctx.registeredEvent);
    ResetEvent(ctx.connDoneEvent);

    appSetConnection(ctx, c);
    return true;
}

bool connRun(AppContext* ctx, WsConnection* c) {
    // Start the reader so the `registered` reply can arrive.
    c.readerThread = CreateThread(null, 0, &readerThreadMain, c, 0, null);
    if (c.readerThread is null) { logWinHttpFailure("CreateThread(reader)"); return false; }

    // Send the registration message before anything else.
    ByteBuffer reg;
    reg.init();
    if (!buildRegisterMessage(&reg, ctx.cfgConnectionKey, ctx.cfgRequestToken)) {
        reg.freeBuffer();
        connMarkDead(c);
        return false;
    }
    DWORD sent = WinHttpWebSocketSend(c.hWebSocket, WS_UTF8_MESSAGE, reg.data, cast(DWORD) reg.len);
    reg.freeBuffer();
    if (sent != 0) {
        printUIntErr("WebSocket register send failed (Win32 error ", sent);
        connMarkDead(c);
        return false;
    }
    outLine("WebSocket register message sent; waiting for server response.");

    // Wait for `registered` within the registration timeout.
    DWORD w = WaitForSingleObject(ctx.registeredEvent, cast(DWORD) REGISTRATION_TIMEOUT_MS);
    if (w != WAIT_OBJECT_0) {
        // Registration failed or timed out; the reader reports details.
        errLine("WebSocket registration response was not received before timeout.");
        connMarkDead(c);
        WaitForSingleObject(c.readerThread, 10000);
        CloseHandle(c.readerThread);
        c.readerThread = null;
        return false;
    }

    c.stateMutex.lock();
    c.wasRegistered = true;
    c.stateMutex.unlock();
    outLine("WebSocket connected and registered successfully.");

    // Start the writer now that the session is ready.
    c.writerThread = CreateThread(null, 0, &writerThreadMain, c, 0, null);
    if (c.writerThread is null) {
        connMarkDead(c);
        return false;
    }

    // Block until the connection ends.
    WaitForSingleObject(ctx.connDoneEvent, INFINITE);

    // Stop the writer queue and join threads.
    connMarkDead(c);
    if (c.writerThread !is null) {
        WaitForSingleObject(c.writerThread, 10000);
        CloseHandle(c.writerThread);
        c.writerThread = null;
    }
    if (c.readerThread !is null) {
        WaitForSingleObject(c.readerThread, 10000);
        CloseHandle(c.readerThread);
        c.readerThread = null;
    }
    return true;
}

void connTeardown(AppContext* ctx, WsConnection* c) {
    appSetConnection(ctx, null);
    c.queue.destroy();
    c.stateMutex.destroy();
    if (c.hWebSocket !is null) {
        WinHttpWebSocketClose(c.hWebSocket, WS_CLOSE_NORMAL, null, 0);
        WinHttpCloseHandle(c.hWebSocket);
    }
    if (c.hRequest !is null) WinHttpCloseHandle(c.hRequest);
    if (c.hConnect !is null) WinHttpCloseHandle(c.hConnect);
    if (c.hSession !is null) WinHttpCloseHandle(c.hSession);
    c.reasm.freeBuffer();
    jdocFree(&c.doc);
    free(c);
}

// ---------- Reader thread ----------

extern(Windows) uint readerThreadMain(void* arg) {
    WsConnection* c = cast(WsConnection*) arg;
    AppContext* ctx = c.ctx;

    c.lastSeenMs = nowMs();
    if (!jdocInit(&c.doc)) {
        finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
        return 0;
    }

    ubyte* buf = cast(ubyte*) xmalloc(WS_RECV_BUF_CAP);
    if (buf is null) {
        finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
        return 0;
    }

    bool fragmentActive = false;
    bool fragmentBinary = false;

    while (true) {
        if (ctx.shuttingDown) {
            connMarkDead(c);
            finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
            break;
        }
        if (isDead(c)) {
            finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
            break;
        }

        DWORD got = 0;
        uint btype = 0;
        DWORD r = WinHttpWebSocketReceive(c.hWebSocket, buf, cast(DWORD) WS_RECV_BUF_CAP, &got, &btype);
        if (r != 0) {
            if (r == ERROR_WINHTTP_TIMEOUT) {
                // Periodic wakeup: check silence and shutdown.
                ulong silence = nowMs() - c.lastSeenMs;
                if (silence > HEARTBEAT_TIMEOUT_MS) {
                    connMarkDead(c);
                    finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
                    break;
                }
                continue;
            }
            // Real transport error (includes close from the peer teardown).
            connMarkDead(c);
            finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
            break;
        }

        c.lastSeenMs = nowMs();

        switch (btype) {
            case WS_UTF8_MESSAGE:
            case WS_UTF8_FRAGMENT:
            case WS_BINARY_MESSAGE:
            case WS_BINARY_FRAGMENT: {
                bool isFragment = (btype == WS_UTF8_FRAGMENT || btype == WS_BINARY_FRAGMENT);
                bool isBinary = (btype == WS_BINARY_MESSAGE || btype == WS_BINARY_FRAGMENT);

                // Reassemble fragments into one message.
                if (!fragmentActive && isFragment) {
                    fragmentActive = true;
                    fragmentBinary = isBinary;
                    c.reasm.clear();
                }
                if (fragmentActive && isBinary != fragmentBinary) {
                    // Inconsistent fragment types: protocol error.
                    connMarkDead(c);
                    finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
                    goto done;
                }
                if (c.reasm.len + got > WS_RECV_BUF_CAP) {
                    // Oversized message: protocol violation.
                    connMarkDead(c);
                    finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
                    goto done;
                }
                if (got > 0 && !c.reasm.append(buf, got)) {
                    connMarkDead(c);
                    finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
                    goto done;
                }

                if (isFragment) break; // wait for the final fragment

                bool ok;
                if (isBinary) {
                    ok = handleBinaryMessage(ctx, c, c.reasm.data, c.reasm.len);
                } else {
                    ok = handleTextMessage(ctx, c, c.reasm.data, c.reasm.len);
                }
                c.reasm.clear();
                fragmentActive = false;
                if (!ok) {
                    finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
                    goto done;
                }
                break;
            }
            case WS_CLOSE: {
                ushort code = 0;
                DWORD reasonLen = 0;
                ushort[128] reasonBuf;
                DWORD qr = WinHttpWebSocketQueryCloseStatus(c.hWebSocket, &code,
                    cast(void*) reasonBuf, cast(DWORD) reasonBuf.sizeof, &reasonLen);
                if (qr != 0) code = 0;
                // Complete the closing handshake, then report.
                WinHttpWebSocketClose(c.hWebSocket, WS_CLOSE_NORMAL, null, 0);
                connMarkDead(c);
                finishReader(c, ConnCloseKind.CLOSE_SERVER, code);
                goto done;
            }
            default:
                connMarkDead(c);
                finishReader(c, ConnCloseKind.CLOSE_TRANSPORT, 0);
                goto done;
        }
    }
done:
    free(buf);
    return 0;
}

bool isDead(WsConnection* c) {
    c.stateMutex.lock();
    bool d = c.dead;
    c.stateMutex.unlock();
    return d;
}

// finishReader publishes the attempt result and wakes the main thread.
void finishReader(WsConnection* c, ConnCloseKind kind, ushort code) {
    AppContext* ctx = c.ctx;
    c.stateMutex.lock();
    if (c.closeKind == ConnCloseKind.CLOSE_NONE) {
        c.closeKind = kind;
        c.closeCode = code;
    }
    c.stateMutex.unlock();
    if (kind == ConnCloseKind.CLOSE_TRANSPORT) {
        // Close the socket so the writer's sends fail promptly.
        c.queue.close();
    }
    SetEvent(ctx.connDoneEvent);
}

// Publish the attempt result into the context before the connection is freed.
void publishAttemptResult(AppContext* ctx, WsConnection* c) {
    ctx.connMutex.lock();
    ctx.lastCloseKind = cast(int) c.closeKind;
    ctx.lastCloseCode = c.closeCode;
    ctx.lastWasRegistered = c.wasRegistered;
    ctx.connMutex.unlock();
}

// ---------- Text message dispatch ----------

bool handleTextMessage(AppContext* ctx, WsConnection* c, const(ubyte)* data, size_t len) {
    if (len > MAX_CONTROL_MESSAGE_BYTES) return false; // protocol violation
    if (len == 0) return true; // ignore empty keepalives

    int root = jsonParse(&c.doc, cast(const(char)*) data, len);
    if (root < 0) { errLine("WebSocket received invalid JSON."); return false; }

    Str type;
    int typeNode = jsonFindMemberC(&c.doc, root, "type");
    if (typeNode < 0 || !jsonGetString(&c.doc, typeNode, &type)) {
        errLine("WebSocket received a message without a valid type.");
        return false;
    }

    if (strEqC(type, "ping")) {
        ByteBuffer pong;
        pong.init();
        if (!buildPongMessage(&pong)) { pong.freeBuffer(); return false; }
        c.queue.pushControl(&pong);
        return true;
    }
    if (strEqC(type, "registered")) {
        long proto = 0;
        int protoNode = jsonFindMemberC(&c.doc, root, "protocol");
        if (protoNode < 0 || !jsonGetInt(&c.doc, protoNode, &proto) || proto != PROTOCOL_VERSION) {
            return false;
        }
        c.stateMutex.lock();
        bool already = c.ready;
        c.ready = true;
        c.stateMutex.unlock();
        if (!already) SetEvent(ctx.registeredEvent);
        return true;
    }
    if (strEqC(type, "request_start")) return handleRequestStart(ctx, c, root);
    if (strEqC(type, "request_end")) return handleRequestEnd(ctx, c, root);
    if (strEqC(type, "cancel")) return handleCancel(ctx, c, root);

    // Unknown type: protocol error.
    errLine("WebSocket received an unknown message type.");
    return false;
}

bool strEqC(Str s, const(char)* lit) {
    return asciiEqualIgnoreCase(s.ptr, s.len, lit, cstrlen(lit));
}

bool getMessageId(AppContext* ctx, WsConnection* c, int root, ubyte* out16, char* outHex) {
    Str idStr;
    int idNode = jsonFindMemberC(&c.doc, root, "id");
    if (idNode < 0 || !jsonGetString(&c.doc, idNode, &idStr)) return false;
    if (!hexIdToBytes(idStr.ptr, idStr.len, out16)) return false;
    bytesToHexId(out16, outHex);
    return true;
}

// request_start: validate fields, create the job, store headers.
bool handleRequestStart(AppContext* ctx, WsConnection* c, int root) {
    ubyte[REQUEST_ID_BYTES] id16;
    char[REQUEST_ID_HEX_CHARS + 1] idHex;
    if (!getMessageId(ctx, c, root, id16.ptr, idHex.ptr)) return false;

    Str method;
    int methodNode = jsonFindMemberC(&c.doc, root, "method");
    if (methodNode < 0 || !jsonGetString(&c.doc, methodNode, &method)) return false;
    if (method.len == 0 || method.len >= 32 || hasControlChars(method.ptr, method.len)) return false;

    Str path;
    int pathNode = jsonFindMemberC(&c.doc, root, "path");
    if (pathNode < 0 || !jsonGetString(&c.doc, pathNode, &path)) return false;
    if (path.len == 0 || path.ptr[0] != '/' || hasControlChars(path.ptr, path.len)) return false;
    errStr("WebSocket request received: ", "WebSocket request received: ".length);
    errStr(method.ptr, method.len);
    errStr(" ", 1);
    errStr(path.ptr, path.len);
    errLine("");

    Str query;
    int queryNode = jsonFindMemberC(&c.doc, root, "query");
    if (queryNode < 0 || !jsonGetString(&c.doc, queryNode, &query)) return false;
    if (query.len > 0 && query.ptr[0] != '?') return false;
    if (hasControlChars(query.ptr, query.len)) return false;

    long bodyLength = 0;
    int blNode = jsonFindMemberC(&c.doc, root, "bodyLength");
    if (blNode < 0 || !jsonGetInt(&c.doc, blNode, &bodyLength)) return false;
    if (bodyLength < 0 || cast(ulong) bodyLength > MAX_REQUEST_BODY_BYTES) return false;

    int headersNode = jsonFindMemberC(&c.doc, root, "headers");
    if (headersNode < 0) return false;
    JsonNode* hArr = &c.doc.nodes[headersNode];
    if (hArr.kind != J_ARR) return false;

    Job* job = jobCreate(ctx, id16.ptr);
    if (job is null) {
        // Duplicate active ID is a protocol violation; a full table or failed
        // allocation is reported as 503 to the caller instead.
        Job* duplicate = jobFind(ctx, id16.ptr);
        if (duplicate !is null) { jobRelease(duplicate); return false; }
        sendRejectError(ctx, idHex.ptr, 503, "overloaded", "Too many pending requests.");
        return true;
    }

    // Copy strings into the job arena (the JSON doc is reused per message).
    // Stored slices must survive all subsequent header appends.
    bool ok = job.headerArena.reserve(path.len + query.len + 2
        + MAX_HEADER_BYTES + 2 * MAX_HEADER_COUNT);
    memcpy(job.methodBuf.ptr, method.ptr, method.len);
    job.methodLen = method.len;
    size_t off = job.headerArena.len;
    ok = ok && job.headerArena.append(path.ptr, path.len) && job.headerArena.appendByte(0);
    job.path = strOf(cast(const(char)*)(job.headerArena.data + off), path.len);
    off = job.headerArena.len;
    ok = ok && job.headerArena.append(query.ptr, query.len) && job.headerArena.appendByte(0);
    job.query = strOf(cast(const(char)*)(job.headerArena.data + off), query.len);

    size_t totalHeaderBytes = 0;
    if (ok) {
        int child = hArr.firstChild;
        while (child >= 0 && ok) {
            JsonNode* pair = &c.doc.nodes[child];
            if (pair.kind != J_ARR || pair.childCount != 2) { ok = false; break; }
            int nameIdx = pair.firstChild;
            int valIdx = c.doc.nodes[nameIdx].nextSibling;
            Str name, value;
            if (!jsonGetString(&c.doc, nameIdx, &name) || !jsonGetString(&c.doc, valIdx, &value)) {
                ok = false;
                break;
            }
            if (name.len == 0) { ok = false; break; }
            totalHeaderBytes += name.len + value.len;
            if (totalHeaderBytes > MAX_HEADER_BYTES) { ok = false; break; }
            if (!jobStoreHeaders(job, name, value)) { ok = false; break; }
            child = pair.nextSibling;
        }
    }

    job.bodyLength = cast(ulong) bodyLength;

    if (!ok) {
        jobUnregister(ctx, job);
        sendRejectError(ctx, idHex.ptr, 400, "invalid_request", "The request could not be relayed.");
        return true;
    }

    job.state = JobState.J_RECEIVING;
    return true;
}

// request_end: verify body length and queue the job for a worker.
bool handleRequestEnd(AppContext* ctx, WsConnection* c, int root) {
    ubyte[REQUEST_ID_BYTES] id16;
    char[REQUEST_ID_HEX_CHARS + 1] idHex;
    if (!getMessageId(ctx, c, root, id16.ptr, idHex.ptr)) return false;

    Job* job = jobFind(ctx, id16.ptr);
    if (job is null) {
        // Late frame for a canceled/finished request: ignore.
        return true;
    }
    ctx.jobMutex.lock();
    bool valid = job.state == JobState.J_RECEIVING && job.body.len == job.bodyLength;
    ctx.jobMutex.unlock();
    if (!valid) {
        // Body mismatch or unexpected end: fail the request, keep the session.
        job.cancel = true;
        sendRejectError(ctx, idHex.ptr, 400, "invalid_request_body", "Request body length mismatch.");
        jobUnregister(ctx, job);
        jobRelease(job);
        return true;
    }
    // Transfer the lookup reference to the queue and then the worker.
    jobMarkReady(ctx, job);
    return true;
}

// cancel: flag the job and free body-phase jobs immediately.
bool handleCancel(AppContext* ctx, WsConnection* c, int root) {
    ubyte[REQUEST_ID_BYTES] id16;
    char[REQUEST_ID_HEX_CHARS + 1] idHex;
    if (!getMessageId(ctx, c, root, id16.ptr, idHex.ptr)) return false;

    Job* job = jobFind(ctx, id16.ptr);
    if (job is null) return true; // late cancel for a finished job: ignore
    jobCancel(ctx, job, true);
    jobRelease(job);
    return true;
}

// Binary body frame: first 16 bytes = request ID, rest = body bytes.
bool handleBinaryMessage(AppContext* ctx, WsConnection* c, const(ubyte)* data, size_t len) {
    if (len < REQUEST_ID_BYTES) return false;
    const(ubyte)* payload = data + REQUEST_ID_BYTES;
    size_t payloadLen = len - REQUEST_ID_BYTES;
    if (payloadLen > MAX_BINARY_PAYLOAD_BYTES) return false;

    Job* job = jobFind(ctx, data);
    if (job is null) {
        // Late frame for a canceled/finished request: ignore.
        return true;
    }
    ctx.jobMutex.lock();
    bool ok = job.state == JobState.J_RECEIVING;
    if (ok) {
        if (payloadLen == 0) {
            // Empty chunks are not sent; treat as a protocol violation.
            ok = false;
        } else if (job.body.len + payloadLen > job.bodyLength
                || job.body.len + payloadLen > MAX_REQUEST_BODY_BYTES) {
            ok = false; // exceeds the announced bodyLength
        }
    }
    if (ok) ok = job.body.append(payload, payloadLen);
    ctx.jobMutex.unlock();
    jobRelease(job);
    return ok;
}

// Send a response_error for a request that never became a job.
void sendRejectError(AppContext* ctx, const(char)* idHex, int status, const(char)* code, const(char)* message) {
    void* c = appConnection(ctx);
    if (c is null || !connIsReady(c)) return;
    OutQueue* q = cast(OutQueue*) connOutQueue(c);
    if (q is null) return;
    ByteBuffer b;
    b.init();
    if (buildResponseErrorMessage(&b, idHex, status, code, message)) {
        q.pushControl(&b);
    } else {
        b.freeBuffer();
    }
}

// ---------- Writer thread ----------

extern(Windows) uint writerThreadMain(void* arg) {
    WsConnection* c = cast(WsConnection*) arg;

    while (true) {
        OutMsg* msg = c.queue.pop();
        if (msg is null) break; // closed and drained

        uint btype = msg.binary ? WS_BINARY_MESSAGE : WS_UTF8_MESSAGE;
        DWORD r = WinHttpWebSocketSend(c.hWebSocket, btype, msg.data.data, cast(DWORD) msg.data.len);
        freeMsg(msg);
        if (r != 0) {
            printUIntErr("WebSocket send failed, Win32 error ", r);
            connMarkDead(c);
            break;
        }
        if (c.ctx.shuttingDown) {
            connMarkDead(c);
            break;
        }
    }
    return 0;
}
