// Relay engine for betterC: central context, job registry, worker pool,
// outbound WebSocket message queues, and cancellation.
// Mirrored against web/src/httpProxy.ts + web/src/pendingRequests.ts.

module relay;

import buffers;
import protocol;
import sync;
import win32_defs;
import winhttp_defs;
import core.stdc.stdlib : free;
import core.stdc.string : memcpy;

// ---------- Job model ----------

enum JobState : int {
    J_RECEIVING = 0, // waiting for request body frames
    J_READY = 1,     // body complete, waiting for a worker
    J_EXECUTING = 2, // worker is running the upstream request
}

struct HeaderPairD {
    Str name;
    Str value;
}

struct Job {
    ubyte[REQUEST_ID_BYTES] id;
    char[REQUEST_ID_HEX_CHARS + 1] idHex;

    JobState state;
    int refs; // registry plus queue/worker and temporary reader references

    // Request data. method is a fixed buffer; path/query/headers point into headerArena.
    char[32] methodBuf;
    size_t methodLen;
    Str path;
    Str query;
    ByteBuffer headerArena;
    HeaderPairD[MAX_HEADER_COUNT] headers;
    size_t headerCount;

    ulong bodyLength; // expected total body size from request_start
    ByteBuffer body;  // accumulated request body bytes

    // Execution state (also touched by cancel paths under the registry lock).
    bool cancel;
    bool responseStarted;

    // Ready-queue linkage (valid only while J_READY and in the queue).
    Job* nextReady;
}

// ---------- Outbound message queue ----------
// One queue per WebSocket connection. Control messages (pong, response_start,
// response_end, response_error) take priority over binary body chunks so that
// heartbeats and status transitions are never delayed behind bulk streaming.

struct OutMsg {
    OutMsg* next;
    bool binary;
    ByteBuffer data;
}

struct OutQueue {
    Mutex m;
    CondVar cv;
    OutMsg* hiHead;
    OutMsg* hiTail;
    OutMsg* loHead;
    OutMsg* loTail;
    size_t bytes;   // queued binary bytes (low priority)
    int hiCount;    // queued control messages
    bool closed;

    void init() {
        m.init();
        cv.init();
    }

    void destroy() {
        freeAll();
        m.destroy();
        cv.destroy();
    }

    void freeAll() {
        OutMsg* p = hiHead;
        while (p !is null) { OutMsg* n = p.next; freeMsg(p); p = n; }
        hiHead = null;
        hiTail = null;
        p = loHead;
        while (p !is null) { OutMsg* n = p.next; freeMsg(p); p = n; }
        loHead = null;
        loTail = null;
        bytes = 0;
        hiCount = 0;
    }

    // Close the queue and wake waiters. Queued messages are dropped.
    void close() {
        m.lock();
        closed = true;
        m.unlock();
        cv.broadcast();
    }

    // Enqueue a control message. Takes ownership of data on success.
    bool pushControl(ByteBuffer* data) {
        m.lock();
        bool ok = false;
        if (!closed && hiCount < 256) {
            OutMsg* msg = cast(OutMsg*) xcalloc(OutMsg.sizeof);
            if (msg !is null) {
                msg.data.data = data.data;
                msg.data.len = data.len;
                msg.data.cap = data.cap;
                data.data = null;
                data.len = 0;
                data.cap = 0;
                if (hiTail is null) hiHead = msg; else hiTail.next = msg;
                hiTail = msg;
                hiCount++;
                ok = true;
            }
        }
        m.unlock();
        if (ok) cv.signal();
        else data.freeBuffer();
        return ok;
    }

    // Enqueue a binary frame with backpressure. Blocks while the byte budget
    // is exhausted so slow sockets slow the upstream reads instead of growing
    // memory without bound. Returns false when the queue is closed.
    bool pushOrdered(const(ubyte)* payload, size_t len, const(ubyte)* id = null) {
        size_t wireLen = len + (id is null ? 0 : REQUEST_ID_BYTES);
        m.lock();
        for (;;) {
            if (closed) { m.unlock(); return false; }
            if (bytes + wireLen <= MAX_OUTBOUND_WS_QUEUE_BYTES) break;
            cv.wait(&m, 250);
            if (closed) { m.unlock(); return false; }
        }
        OutMsg* msg = cast(OutMsg*) xcalloc(OutMsg.sizeof);
        if (msg is null || (id !is null && !msg.data.append(id, REQUEST_ID_BYTES))
                || !msg.data.append(payload, len)) {
            if (msg !is null) freeMsg(msg);
            m.unlock();
            return false;
        }
        msg.binary = id !is null;
        if (loTail is null) loHead = msg; else loTail.next = msg;
        loTail = msg;
        bytes += wireLen;
        m.unlock();
        cv.signal();
        return true;
    }

    // Pop the next message, control messages first. Blocks while empty unless
    // the queue is closed. Returns null when closed and drained.
    OutMsg* pop() {
        m.lock();
        for (;;) {
            if (hiHead !is null) {
                OutMsg* msg = hiHead;
                hiHead = msg.next;
                if (hiHead is null) hiTail = null;
                hiCount--;
                m.unlock();
                return msg;
            }
            if (loHead !is null) {
                OutMsg* msg = loHead;
                loHead = msg.next;
                if (loHead is null) loTail = null;
                bytes -= msg.data.len;
                m.unlock();
                cv.broadcast(); // wake producers waiting for the byte budget
                return msg;
            }
            if (closed) { m.unlock(); return null; }
            cv.wait(&m, 250);
        }
    }
}

void freeMsg(OutMsg* msg) {
    if (msg is null) return;
    msg.data.freeBuffer();
    free(msg);
}

// ---------- App context ----------

struct AppContext {
    // Configuration (owned by config.d file buffer, process lifetime).
    Str cfgUrl;
    Str cfgConnectionKey;
    Str cfgRequestToken;
    Str cfgLocalUrl;
    Str cfgLocalToken;
    ByteBuffer localBase; // LOCAL_URL (no trailing slash), built once at startup

    // Job registry.
    Mutex jobMutex;
    Job*[MAX_PENDING_REQUESTS_PER_APP] jobs; // null = free slot

    // Ready queue for workers.
    Mutex readyMutex;
    CondVar readyCond;
    Job* readyHead;
    Job* readyTail;
    bool workersRunning;

    // Current WebSocket connection, guarded by connMutex.
    Mutex connMutex;
    void* conn; // WsConnection* from ws_client; null when disconnected
    bool shuttingDown;

    // Events.
    HANDLE registeredEvent; // set when the current connection gets `registered`
    HANDLE connDoneEvent;   // set when the current connection attempt ends
    HANDLE shutdownEvent;   // set by the console control handler

    // Result of the last connection attempt, guarded by connMutex.
    int lastCloseKind;  // ConnCloseKind
    ushort lastCloseCode;
    bool lastWasRegistered;

    // RNG for reconnect jitter (guarded by readyMutex).
    uint rngState;
}

__gshared AppContext g_app;

// ---------- Registry / job lifecycle ----------

// Create and register a job. Returns null if a job with the same ID is active,
// the table is full, or the process is shutting down.
Job* jobCreate(AppContext* ctx, const(ubyte)* id16) {
    Job* job = cast(Job*) xcalloc(Job.sizeof);
    if (job is null) return null;
    memcpy(job.id.ptr, id16, REQUEST_ID_BYTES);
    bytesToHexId(id16, job.idHex.ptr);

    ctx.jobMutex.lock();
    if (ctx.shuttingDown) {
        ctx.jobMutex.unlock();
        freeJob(job);
        return null;
    }
    for (size_t i = 0; i < MAX_PENDING_REQUESTS_PER_APP; i++) {
        if (ctx.jobs[i] !is null && idEquals(ctx.jobs[i].id.ptr, id16)) {
            ctx.jobMutex.unlock();
            freeJob(job);
            return null; // duplicate active request ID
        }
    }
    size_t slot = MAX_PENDING_REQUESTS_PER_APP;
    for (size_t i = 0; i < MAX_PENDING_REQUESTS_PER_APP; i++) {
        if (ctx.jobs[i] is null) { slot = i; break; }
    }
    if (slot == MAX_PENDING_REQUESTS_PER_APP) {
        ctx.jobMutex.unlock();
        freeJob(job);
        return null; // table full
    }
    job.refs = 1;
    ctx.jobs[slot] = job;
    ctx.jobMutex.unlock();
    return job;
}

// Look up an active job. Returns null when unknown (late frames are ignored by
// the caller).
Job* jobFind(AppContext* ctx, const(ubyte)* id16) {
    ctx.jobMutex.lock();
    Job* found = null;
    for (size_t i = 0; i < MAX_PENDING_REQUESTS_PER_APP; i++) {
        Job* j = ctx.jobs[i];
        if (j !is null && idEquals(j.id.ptr, id16)) {
            jobRetain(j);
            found = j;
            break;
        }
    }
    ctx.jobMutex.unlock();
    return found;
}

// Remove a job from the registry. Decrements its registry reference.
void jobUnregister(AppContext* ctx, Job* job) {
    ctx.jobMutex.lock();
    for (size_t i = 0; i < MAX_PENDING_REQUESTS_PER_APP; i++) {
        if (ctx.jobs[i] is job) {
            ctx.jobs[i] = null;
            jobRelease(job);
            break;
        }
    }
    ctx.jobMutex.unlock();
}

void jobRetain(Job* job) {
    import core.atomic : atomicOp;
    atomicOp!"+="(*cast(shared int*) &job.refs, 1);
}

void jobRelease(Job* job) {
    import core.atomic : atomicOp;
    if (job is null) return;
    if (atomicOp!"-="(*cast(shared int*) &job.refs, 1) == 0) freeJob(job);
}

void freeJob(Job* job) {
    if (job is null) return;
    job.headerArena.freeBuffer();
    job.body.freeBuffer();
    free(job);
}

// Enqueue a completed body for a worker.
void jobMarkReady(AppContext* ctx, Job* job) {
    job.state = JobState.J_READY;
    ctx.readyMutex.lock();
    if (ctx.readyTail is null) ctx.readyHead = job; else ctx.readyTail.nextReady = job;
    ctx.readyTail = job;
    ctx.readyMutex.unlock();
    ctx.readyCond.signal();
}

// Pop a job for a worker. Returns null when the pool is stopping.
Job* jobPopReady(AppContext* ctx) {
    ctx.readyMutex.lock();
    for (;;) {
        if (ctx.readyHead !is null) {
            Job* job = ctx.readyHead;
            ctx.readyHead = job.nextReady;
            if (ctx.readyHead is null) ctx.readyTail = null;
            job.nextReady = null;
            ctx.readyMutex.unlock();
            return job;
        }
        if (!ctx.workersRunning) { ctx.readyMutex.unlock(); return null; }
        ctx.readyCond.wait(&ctx.readyMutex, 250);
    }
}

// Job fields used for the ready queue linkage (lives only while queued).
// Declared here so Job above can keep a single allocation.

// ---------- Cancellation ----------

// Cancel one job. Body-phase jobs are freed immediately; queued and executing
// jobs are flagged and finish asynchronously.
void jobCancel(AppContext* ctx, Job* job, bool sendEnd) {
    job.cancel = true;
    bool wasReceiving = false;
    ctx.jobMutex.lock();
    if (job.state == JobState.J_RECEIVING) {
        job.state = JobState.J_EXECUTING; // block re-entry via registry slots
        wasReceiving = true;
    }
    ctx.jobMutex.unlock();
    if (wasReceiving) {
        jobUnregister(ctx, job);
    }
    if (sendEnd) {
        sendResponseEndCanceled(ctx, job);
    }
}

// Cancel every active job; used when the connection drops or on shutdown.
void cancelAllJobs(AppContext* ctx) {
    ctx.jobMutex.lock();
    for (size_t i = 0; i < MAX_PENDING_REQUESTS_PER_APP; i++) {
        Job* j = ctx.jobs[i];
        if (j is null) continue;
        if (j.state == JobState.J_RECEIVING) {
            j.state = JobState.J_EXECUTING;
            ctx.jobs[i] = null;
            j.cancel = true;
            jobRelease(j); // registry reference
        } else {
            j.cancel = true;
        }
    }
    ctx.jobMutex.unlock();
}

// ---------- Worker pool ----------

extern(Windows) uint workerThreadMain(void* arg);

bool workersStart(AppContext* ctx) {
    ctx.workersRunning = true;
    for (size_t i = 0; i < WORKER_THREAD_COUNT; i++) {
        HANDLE h = CreateThread(null, 0, &workerThreadMain, ctx, 0, null);
        if (h is null) {
            ctx.readyMutex.lock();
            ctx.workersRunning = false;
            ctx.readyCond.broadcast();
            ctx.readyMutex.unlock();
            return false;
        }
        // Detach: store the handle so shutdown can wait for it.
        workerHandles[i] = h;
    }
    return true;
}

void workersStop(AppContext* ctx) {
    ctx.readyMutex.lock();
    ctx.workersRunning = false;
    ctx.readyCond.broadcast();
    ctx.readyMutex.unlock();
    for (size_t i = 0; i < WORKER_THREAD_COUNT; i++) {
        if (workerHandles[i] !is null) {
            WaitForSingleObject(workerHandles[i], 15000);
            CloseHandle(workerHandles[i]);
            workerHandles[i] = null;
        }
    }
}

// Drain the ready queue after workers stop; frees queued jobs.
void drainReadyQueue(AppContext* ctx) {
    for (;;) {
        ctx.readyMutex.lock();
        Job* job = ctx.readyHead;
        if (job !is null) {
            ctx.readyHead = job.nextReady;
            if (ctx.readyHead is null) ctx.readyTail = null;
            job.nextReady = null;
        }
        ctx.readyMutex.unlock();
        if (job is null) return;
        jobUnregister(ctx, job);
        jobRelease(job);
    }
}

__gshared HANDLE[WORKER_THREAD_COUNT] workerHandles;
enum size_t WORKER_THREAD_COUNT = 4;

// ---------- Context setup / teardown ----------

bool appContextInit(AppContext* ctx) {
    import core.stdc.string : memset;
    memset(ctx, 0, AppContext.sizeof);
    ctx.jobMutex.init();
    ctx.readyMutex.init();
    ctx.readyCond.init();
    ctx.connMutex.init();
    ctx.registeredEvent = CreateEventW(null, 1, 0, null);
    ctx.connDoneEvent = CreateEventW(null, 1, 0, null);
    ctx.shutdownEvent = CreateEventW(null, 1, 0, null);
    if (ctx.registeredEvent is null || ctx.connDoneEvent is null || ctx.shutdownEvent is null) {
        return false;
    }
    ctx.rngState = cast(uint) (GetTickCount64() | 1);
    return true;
}

void appContextDestroy(AppContext* ctx) {
    if (ctx.registeredEvent !is null) CloseHandle(ctx.registeredEvent);
    if (ctx.connDoneEvent !is null) CloseHandle(ctx.connDoneEvent);
    if (ctx.shutdownEvent !is null) CloseHandle(ctx.shutdownEvent);
    ctx.jobMutex.destroy();
    ctx.readyMutex.destroy();
    ctx.connMutex.destroy();
    ctx.localBase.freeBuffer();
}

uint nextRandom(AppContext* ctx) {
    ctx.readyMutex.lock();
    uint x = ctx.rngState;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    ctx.rngState = x;
    ctx.readyMutex.unlock();
    return x;
}

// ---------- App -> web senders ----------

// These need the current connection's outbound queue. ws_client.d publishes the
// active connection through appSetConnection; when no connection is ready the
// messages are dropped (the connection is going away anyway).

struct ConnectionApi {
    OutQueue* queue;
}

void appSetConnection(AppContext* ctx, void* conn) {
    ctx.connMutex.lock();
    ctx.conn = conn;
    ctx.connMutex.unlock();
}

void* appConnection(AppContext* ctx) {
    ctx.connMutex.lock();
    void* c = ctx.conn;
    ctx.connMutex.unlock();
    return c;
}

// Implemented by ws_client.d (which owns WsConnection) and linked from there.
extern(C) void* connOutQueue(void* conn);
extern(C) bool connIsReady(void* conn);

bool sendControlJson(AppContext* ctx, ByteBuffer* data) {
    void* c = appConnection(ctx);
    if (c is null || !connIsReady(c)) { data.freeBuffer(); return false; }
    OutQueue* q = cast(OutQueue*) connOutQueue(c);
    if (q is null) { data.freeBuffer(); return false; }
    return q.pushControl(data);
}

void sendResponseEndCanceled(AppContext* ctx, Job* job) {
    void* c = appConnection(ctx);
    if (c is null || !connIsReady(c)) return;
    OutQueue* q = cast(OutQueue*) connOutQueue(c);
    if (q is null) return;
    ByteBuffer b;
    b.init();
    if (buildResponseEndMessage(&b, job.idHex.ptr, true)) {
        q.pushControl(&b);
    } else {
        b.freeBuffer();
    }
}

void sendResponseError(AppContext* ctx, Job* job, int status, const(char)* code, const(char)* message) {
    void* c = appConnection(ctx);
    if (c is null || !connIsReady(c)) return;
    OutQueue* q = cast(OutQueue*) connOutQueue(c);
    if (q is null) return;
    ByteBuffer b;
    b.init();
    if (buildResponseErrorMessage(&b, job.idHex.ptr, status, code, message)) {
        q.pushControl(&b);
    } else {
        b.freeBuffer();
    }
}
