// Entry point: config lifecycle, startup flow, reconnect loop with backoff,
// and top-level shutdown. betterC: extern(C) main, no runtime initialization.

module app;

import buffers;
import config;
import core.stdc.stdlib : free, exit;
import protocol;
import relay;
import sync;
import upstream;
import win32_defs;
import winhttp_defs;
import ws_client;

// Resolve, connect, send, receive backoff: 1 s doubling to 30 s with jitter.
enum uint BACKOFF_START_MS = 1000;
enum uint BACKOFF_MAX_MS = 30000;

bool g_shuttingDown = false;

extern(Windows) BOOL ctrlHandler(DWORD type) {
    g_shuttingDown = true;
    g_app.shuttingDown = true;
    SetEvent(g_app.shutdownEvent);
    // Give the main thread a moment to clean up; the OS will finish us anyway.
    SetEvent(g_app.connDoneEvent);
    return 1;
}

extern(C) int main(int argc, char** argv) {
    // 1. Configuration lifecycle: create a template config.ini and exit when
    // the file is missing, otherwise parse and validate it.
    Config cfg;
    ConfigLoadStatus st = configLoad(&cfg);
    if (st == ConfigLoadStatus.CFG_TEMPLATE_CREATED) {
        free(cfg.fileBuf);
        return 0;
    }
    if (st != ConfigLoadStatus.CFG_OK) {
        free(cfg.fileBuf);
        return 1;
    }

    // 2. Context and services.
    if (!appContextInit(&g_app)) {
        free(cfg.fileBuf);
        errLine("Error: could not initialize the application context.");
        return 1;
    }
    g_app.cfgUrl = cfg.url;
    g_app.cfgConnectionKey = cfg.connectionKey;
    g_app.cfgRequestToken = cfg.requestToken;
    g_app.cfgLocalUrl = cfg.localUrl;
    g_app.cfgLocalToken = cfg.localToken;

    // Upstream base: LOCAL_URL without trailing slashes; LOCAL_TOKEN is sent as a Bearer header.
    Str baseUrl = cfg.localUrl;
    while (baseUrl.len > 0 && baseUrl.ptr[baseUrl.len - 1] == '/') baseUrl.len--;
    bool ok = g_app.localBase.appendStr(baseUrl);
    if (!ok) {
        free(cfg.fileBuf);
        errLine("Error: out of memory building the upstream base URL.");
        appContextDestroy(&g_app);
        return 1;
    }

    if (!upstreamInit()) {
        free(cfg.fileBuf);
        errLine("Error: could not initialize WinHTTP for the upstream API.");
        appContextDestroy(&g_app);
        return 1;
    }

    if (!workersStart(&g_app)) {
        free(cfg.fileBuf);
        errLine("Error: could not start the worker threads.");
        upstreamShutdown();
        appContextDestroy(&g_app);
        return 1;
    }

    SetConsoleCtrlHandler(&ctrlHandler, 1);

    outLine("vercel-ai-proxy app started.");
    outLine("Connecting to the web project...");

    // 3. Reconnect loop.
    uint backoff = BACKOFF_START_MS;
    int exitCode = 0;
    while (true) {
        if (g_shuttingDown) break;

        bool connected = wsRunOnce(&g_app);

        // Cancel every job left over from this connection.
        cancelAllJobs(&g_app);

        if (g_shuttingDown) break;

        g_app.connMutex.lock();
        ConnCloseKind kind = cast(ConnCloseKind) g_app.lastCloseKind;
        ushort code = g_app.lastCloseCode;
        bool wasRegistered = g_app.lastWasRegistered;
        g_app.connMutex.unlock();

        errStr("WebSocket connection ended: kind=", 33);
        if (kind == ConnCloseKind.CLOSE_SERVER) errStr("server", 6);
        else if (kind == ConnCloseKind.CLOSE_TRANSPORT) errStr("transport", 9);
        else errStr("none", 4);
        errStr(", code=", 7);
        char[8] codeBuf;
        int codePos = 8;
        uint codeValue = code;
        do { codeBuf[--codePos] = cast(char)('0' + (codeValue % 10)); codeValue /= 10; } while (codeValue > 0 && codePos > 0);
        errStr(codeBuf.ptr + codePos, 8 - cast(size_t) codePos);
        errStr(", registered=", 13);
        errLine(wasRegistered ? "yes" : "no");

        if (kind == ConnCloseKind.CLOSE_SERVER) {
            if (code == CLOSE_BAD_KEY) {
                errLine("Error: the web project rejected CONNECTION_KEY (close 4401).");
                errLine("Fix CONNECTION_KEY in config.ini and start the app again.");
                exitCode = 1;
                break;
            }
            if (code == CLOSE_DUPLICATE_TOKEN) {
                errLine("Error: REQUEST_TOKEN is already registered by another active app (close 4409).");
                errLine("Use a unique REQUEST_TOKEN for each app instance.");
                exitCode = 1;
                break;
            }
            if (code == CLOSE_BAD_MESSAGE) {
                errLine("Error: the web project reported a protocol incompatibility (close 4400).");
                errLine("Update the app and the web project to matching versions.");
                errLine("The app stopped after logging the fatal protocol error.");
                exitCode = 1;
                break;
            }
        }

        // Transient failure: reconnect with exponential backoff plus jitter.
        if (wasRegistered) {
            backoff = BACKOFF_START_MS;
        }
        uint wait = backoff + (nextRandom(&g_app) % 500);
        waitForShutdown(wait);
        if (g_shuttingDown) break;
        ulong next = cast(ulong) backoff * 2;
        if (next > BACKOFF_MAX_MS) next = BACKOFF_MAX_MS;
        backoff = cast(uint) next;
    }

    // 4. Shutdown.
    SetConsoleCtrlHandler(&ctrlHandler, 0);
    g_app.shuttingDown = true;
    workersStop(&g_app);
    drainReadyQueue(&g_app);
    cancelAllJobs(&g_app);
    upstreamShutdown();
    free(cfg.fileBuf);
    appContextDestroy(&g_app);
    if (exitCode == 0) outLine("Stopped.");
    return exitCode;
}

// Sleep that wakes early on shutdown.
void waitForShutdown(uint ms) {
    DWORD waited = 0;
    while (waited < ms && !g_shuttingDown) {
        DWORD step = ms - waited;
        if (step > 100) step = 100;
        DWORD w = WaitForSingleObject(g_app.shutdownEvent, step);
        if (w == WAIT_OBJECT_0) {
            g_shuttingDown = true;
            break;
        }
        waited += step;
    }
}
