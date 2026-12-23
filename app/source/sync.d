// Thin synchronization wrappers over Win32 primitives, usable from betterC.

module sync;

import win32_defs;

struct Mutex {
    CRITICAL_SECTION cs;

    void init() {
        InitializeCriticalSection(&cs);
    }

    void destroy() {
        DeleteCriticalSection(&cs);
    }

    void lock() {
        EnterCriticalSection(&cs);
    }

    void unlock() {
        LeaveCriticalSection(&cs);
    }
}

struct CondVar {
    CONDITION_VARIABLE cv;

    void init() {
        InitializeConditionVariable(&cv);
    }

    void signal() {
        WakeConditionVariable(&cv);
    }

    void broadcast() {
        WakeAllConditionVariable(&cv);
    }

    // Caller must hold the associated Mutex. Returns after timeout or signal.
    void wait(Mutex* m, uint timeoutMs = 1000) {
        SleepConditionVariableCS(&cv, &m.cs, timeoutMs);
    }
}

struct LockGuard {
    Mutex* m;

    this(Mutex* mutex) {
        m = mutex;
        m.lock();
    }

    ~this() {
        m.unlock();
    }
}

ulong nowMs() {
    return GetTickCount64();
}

void sleepMs(uint ms) {
    Sleep(ms);
}

struct Thread {
    HANDLE handle;

    bool start(ThreadStartRoutine fn, void* arg) {
        handle = CreateThread(null, 0, fn, arg, 0, null);
        return handle !is null;
    }

    void join(uint timeoutMs = INFINITE) {
        if (handle !is null) {
            WaitForSingleObject(handle, timeoutMs);
            CloseHandle(handle);
            handle = null;
        }
    }

    void closeHandleOnly() {
        if (handle !is null) {
            CloseHandle(handle);
            handle = null;
        }
    }
}
