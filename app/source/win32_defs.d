// Minimal Win32 / kernel32 bindings and console/UTF-8 helpers for betterC.

module win32_defs;

import buffers;

alias HANDLE = void*;
alias HMODULE = void*;
alias BOOL = int;
alias DWORD = uint;
alias UINT = uint;
alias WORD = ushort;
alias WCHAR = ushort;
alias LPWSTR = ushort*;
alias LPCWSTR = const(ushort)*;
alias LPVOID = void*;
alias LPCVOID = const(void)*;
alias SIZE_T = size_t;
alias INT = int;

alias ThreadStartRoutine = extern(Windows) uint function(void*);
alias ConsoleCtrlHandler = extern(Windows) BOOL function(DWORD);

// Opaque Win32 structures, deliberately over-sized/aligned to cover 32/64-bit.
struct CRITICAL_SECTION {
    size_t[8] opaque;
}

struct CONDITION_VARIABLE {
    size_t[2] opaque;
}

struct SECURITY_ATTRIBUTES {
    DWORD nLength;
    LPVOID lpSecurityDescriptor;
    BOOL bInheritHandle;
}

enum HANDLE INVALID_HANDLE_VALUE = cast(HANDLE) -1;

enum DWORD STD_INPUT_HANDLE = 0xFFFFFFF6;
enum DWORD STD_OUTPUT_HANDLE = 0xFFFFFFF5;
enum DWORD STD_ERROR_HANDLE = 0xFFFFFFF4;

enum DWORD INVALID_FILE_ATTRIBUTES = 0xFFFFFFFF;
enum DWORD FILE_ATTRIBUTE_NORMAL = 0x80;
enum DWORD FILE_ATTRIBUTE_DIRECTORY = 0x10;

enum DWORD GENERIC_READ = 0x80000000;
enum DWORD GENERIC_WRITE = 0x40000000;
enum DWORD FILE_SHARE_READ = 0x00000001;
enum DWORD FILE_SHARE_WRITE = 0x00000002;
enum DWORD FILE_SHARE_DELETE = 0x00000004;

enum DWORD CREATE_NEW = 1;
enum DWORD CREATE_ALWAYS = 2;
enum DWORD OPEN_EXISTING = 3;

enum DWORD ERROR_SUCCESS = 0;
enum DWORD ERROR_FILE_NOT_FOUND = 2;
enum DWORD ERROR_PATH_NOT_FOUND = 3;
enum DWORD ERROR_ACCESS_DENIED = 5;
enum DWORD ERROR_FILE_EXISTS = 80;
enum DWORD ERROR_INSUFFICIENT_BUFFER = 122;
enum DWORD ERROR_TIMEOUT = 1460;

enum DWORD WAIT_OBJECT_0 = 0;
enum DWORD WAIT_TIMEOUT = 258;
enum DWORD WAIT_FAILED = 0xFFFFFFFF;
enum DWORD INFINITE = 0xFFFFFFFF;

enum UINT CP_UTF8 = 65001;
enum DWORD WC_ERR_INVALID_CHARS = 0x80;

enum DWORD CTRL_C_EVENT = 0;
enum DWORD CTRL_BREAK_EVENT = 1;
enum DWORD CTRL_CLOSE_EVENT = 2;
enum DWORD CTRL_LOGOFF_EVENT = 5;
enum DWORD CTRL_SHUTDOWN_EVENT = 6;

extern(Windows) {
    HANDLE GetStdHandle(DWORD nStdHandle);
    BOOL WriteFile(HANDLE hFile, const(void)* lpBuffer, DWORD nNumberOfBytesToWrite,
                   DWORD* lpNumberOfBytesWritten, void* lpOverlapped);
    BOOL ReadFile(HANDLE hFile, void* lpBuffer, DWORD nNumberOfBytesToRead,
                  DWORD* lpNumberOfBytesRead, void* lpOverlapped);
    BOOL FlushFileBuffers(HANDLE hFile);
    DWORD GetLastError();
    DWORD GetModuleFileNameW(HMODULE hModule, LPWSTR lpFilename, DWORD nSize);
    DWORD GetFileAttributesW(LPCWSTR lpFileName);
    HANDLE CreateFileW(LPCWSTR lpFileName, DWORD dwDesiredAccess, DWORD dwShareMode,
                       SECURITY_ATTRIBUTES* lpSecurityAttributes, DWORD dwCreationDisposition,
                       DWORD dwFlagsAndAttributes, HANDLE hTemplateFile);
    BOOL GetFileSizeEx(HANDLE hFile, long* lpFileSize);
    BOOL CloseHandle(HANDLE hObject);
    DWORD MultiByteToWideChar(UINT CodePage, DWORD dwFlags, const(char)* lpMultiByteStr,
                              int cbMultiByte, LPWSTR lpWideCharStr, int cchWideChar);
    int WideCharToMultiByte(UINT CodePage, DWORD dwFlags, LPCWSTR lpWideCharStr, int cchWideChar,
                            char* lpMultiByteStr, int cbMultiByte, const(char)* lpDefaultChar,
                            int* lpUsedDefaultChar);
    HANDLE CreateThread(SECURITY_ATTRIBUTES* lpThreadAttributes, SIZE_T dwStackSize,
                        ThreadStartRoutine lpStartAddress, LPVOID lpParameter,
                        DWORD dwCreationFlags, DWORD* lpThreadId);
    DWORD WaitForSingleObject(HANDLE hHandle, DWORD dwMilliseconds);
    void Sleep(DWORD dwMilliseconds);
    ulong GetTickCount64();
    HANDLE CreateEventW(SECURITY_ATTRIBUTES* lpEventAttributes, BOOL bManualReset,
                        BOOL bInitialState, LPCWSTR lpName);
    BOOL SetEvent(HANDLE hEvent);
    BOOL ResetEvent(HANDLE hEvent);
    void InitializeCriticalSection(CRITICAL_SECTION* lpCriticalSection);
    void DeleteCriticalSection(CRITICAL_SECTION* lpCriticalSection);
    void EnterCriticalSection(CRITICAL_SECTION* lpCriticalSection);
    void LeaveCriticalSection(CRITICAL_SECTION* lpCriticalSection);
    void InitializeConditionVariable(CONDITION_VARIABLE* ConditionVariable);
    BOOL SleepConditionVariableCS(CONDITION_VARIABLE* ConditionVariable,
                                  CRITICAL_SECTION* CriticalSection, DWORD dwMilliseconds);
    void WakeConditionVariable(CONDITION_VARIABLE* ConditionVariable);
    void WakeAllConditionVariable(CONDITION_VARIABLE* ConditionVariable);
    BOOL SetConsoleCtrlHandler(ConsoleCtrlHandler HandlerRoutine, BOOL Add);
    void ExitProcess(UINT uExitCode);
}

// ---------- Console output ----------

void consoleWrite(HANDLE h, const(char)* s, size_t len) {
    if (s is null || len == 0) return;
    if (h is null || h == INVALID_HANDLE_VALUE) return;
    size_t off = 0;
    while (off < len) {
        DWORD chunk = cast(DWORD)(len - off > 4096 ? 4096 : len - off);
        DWORD written = 0;
        if (!WriteFile(h, s + off, chunk, &written, null) || written == 0) break;
        off += written;
    }
}

void outStr(const(char)* s, size_t len) {
    consoleWrite(GetStdHandle(STD_OUTPUT_HANDLE), s, len);
}

void outLine(const(char)* s) {
    outStr(s, cstrlen(s));
    outStr("\r\n", 2);
}

void outStr(Str s) {
    outStr(s.ptr, s.len);
}

void errStr(const(char)* s, size_t len) {
    consoleWrite(GetStdHandle(STD_ERROR_HANDLE), s, len);
}

void errLine(const(char)* s) {
    errStr(s, cstrlen(s));
    errStr("\r\n", 2);
}

void errStr(Str s) {
    errStr(s.ptr, s.len);
}

void outInt(long v) {
    char[32] buf;
    int pos = 32;
    bool neg = v < 0;
    ulong uv = neg ? cast(ulong)(-v) : cast(ulong) v;
    if (uv == 0) {
        pos--;
        buf[pos] = '0';
    } else {
        while (uv > 0 && pos > 0) {
            pos--;
            buf[pos] = cast(char)('0' + (uv % 10));
            uv /= 10;
        }
        if (neg && pos > 0) {
            pos--;
            buf[pos] = '-';
        }
    }
    outStr(buf.ptr + pos, 32 - cast(size_t) pos);
}

// ---------- UTF-8 <. UTF-16 conversion ----------

// Convert UTF-8 bytes to a malloc'd, NUL-terminated UTF-16 string.
// Returns null on failure. *outChars receives the WCHAR count (excluding NUL).
ushort* utf8ToWide(const(char)* s, size_t len, size_t* outChars = null) {
    if (outChars !is null) *outChars = 0;
    if (len == 0) {
        ushort* empty = cast(ushort*) xmalloc(2);
        if (empty is null) return null;
        empty[0] = 0;
        return empty;
    }
    if (len > 0x7FFFFFFF) return null;
    int needed = MultiByteToWideChar(CP_UTF8, 0, s, cast(int) len, null, 0);
    if (needed <= 0) return null;
    ushort* buf = cast(ushort*) xmalloc((cast(size_t) needed + 1) * 2);
    if (buf is null) return null;
    int got = MultiByteToWideChar(CP_UTF8, 0, s, cast(int) len, buf, needed);
    if (got <= 0) {
        import core.stdc.stdlib : free;
        free(buf);
        return null;
    }
    buf[got] = 0;
    if (outChars !is null) *outChars = cast(size_t) got;
    return buf;
}

// Convert UTF-16 characters to a malloc'd, NUL-terminated UTF-8 string.
// Returns null on failure. *outBytes receives the byte count (excluding NUL).
char* wideToUtf8(const(ushort)* w, size_t wlen, size_t* outBytes = null) {
    if (outBytes !is null) *outBytes = 0;
    if (wlen == 0) {
        char* empty = cast(char*) xmalloc(1);
        if (empty is null) return null;
        empty[0] = '\0';
        return empty;
    }
    if (wlen > 0x7FFFFFFF) return null;
    int needed = WideCharToMultiByte(CP_UTF8, 0, w, cast(int) wlen, null, 0, null, null);
    if (needed <= 0) return null;
    char* buf = cast(char*) xmalloc(cast(size_t) needed + 1);
    if (buf is null) return null;
    int got = WideCharToMultiByte(CP_UTF8, 0, w, cast(int) wlen, buf, needed, null, null);
    if (got <= 0) {
        import core.stdc.stdlib : free;
        free(buf);
        return null;
    }
    buf[got] = '\0';
    if (outBytes !is null) *outBytes = cast(size_t) got;
    return buf;
}
