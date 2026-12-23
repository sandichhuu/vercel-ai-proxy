// Manual memory and byte buffer helpers for betterC builds.
// All storage is malloc/realloc/free backed; no GC allocations are used.

module buffers;

import core.stdc.stdlib : malloc, realloc, free;
import core.stdc.string : memcpy, memset;

extern(C) void* memmove(void*, const(void)*, size_t);

struct Str {
    const(char)* ptr;
    size_t len;

    bool empty() const {
        return len == 0 || ptr is null;
    }
}

Str strOf(const(char)* p, size_t n) {
    Str s;
    s.ptr = p;
    s.len = n;
    return s;
}

Str strLiteral(const(char)* p) {
    size_t n = 0;
    while (p[n] != '\0') n++;
    return strOf(p, n);
}

struct ByteBuffer {
    ubyte* data;
    size_t len;
    size_t cap;

    void init() {
        data = null;
        len = 0;
        cap = 0;
    }

    void clear() {
        len = 0;
    }

    bool reserve(size_t needed) {
        if (needed <= cap) return true;
        size_t newCap = cap == 0 ? 256 : cap;
        while (newCap < needed) {
            if (newCap > size_t.max / 2) {
                newCap = needed;
                break;
            }
            newCap *= 2;
        }
        void* p = realloc(data, newCap);
        if (p is null) return false;
        data = cast(ubyte*) p;
        cap = newCap;
        return true;
    }

    bool append(const(void)* src, size_t n) {
        if (n == 0) return true;
        if (len > size_t.max - n) return false;
        if (!reserve(len + n)) return false;
        memcpy(data + len, src, n);
        len += n;
        return true;
    }

    bool appendByte(ubyte b) {
        return append(&b, 1);
    }

    bool appendStr(Str s) {
        return append(s.ptr, s.len);
    }

    bool appendC(const(char)* p) {
        return append(p, cstrlen(p));
    }

    bool setLength(size_t n) {
        if (!reserve(n)) return false;
        len = n;
        return true;
    }

    void freeBuffer() {
        if (data !is null) {
            free(data);
            data = null;
        }
        len = 0;
        cap = 0;
    }
}

size_t cstrlen(const(char)* p) {
    if (p is null) return 0;
    size_t n = 0;
    while (p[n] != '\0') n++;
    return n;
}

size_t wstrlen(const(ushort)* p) {
    if (p is null) return 0;
    size_t n = 0;
    while (p[n] != 0) n++;
    return n;
}

void* xmalloc(size_t n) {
    if (n == 0) n = 1;
    return malloc(n);
}

void* xcalloc(size_t n) {
    if (n == 0) n = 1;
    void* p = malloc(n);
    if (p !is null) memset(p, 0, n);
    return p;
}

bool bytesEqual(const(ubyte)* a, const(ubyte)* b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (a[i] != b[i]) return false;
    }
    return true;
}

bool bytesEqualStr(const(ubyte)* a, const(char)* b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (a[i] != cast(ubyte) b[i]) return false;
    }
    return true;
}

bool asciiEqualIgnoreCase(const(char)* a, size_t aLen, const(char)* b, size_t bLen) {
    if (aLen != bLen) return false;
    for (size_t i = 0; i < aLen; i++) {
        char ca = a[i];
        char cb = b[i];
        if (ca >= 'A' && ca <= 'Z') ca = cast(char)(ca - 'A' + 'a');
        if (cb >= 'A' && cb <= 'Z') cb = cast(char)(cb - 'A' + 'a');
        if (ca != cb) return false;
    }
    return true;
}

bool asciiEqualIgnoreCaseStr(Str a, const(char)* b, size_t bLen) {
    if (a.ptr is null) return bLen == 0;
    return asciiEqualIgnoreCase(a.ptr, a.len, b, bLen);
}

bool asciiStartsWithIgnoreCase(const(char)* s, size_t len, const(char)* prefix) {
    size_t plen = cstrlen(prefix);
    if (len < plen) return false;
    return asciiEqualIgnoreCase(s, plen, prefix, plen);
}

// Copy a byte range into a malloc'd, NUL-terminated buffer.
char* dupCString(const(char)* src, size_t len, size_t* outLen = null) {
    char* p = cast(char*) xmalloc(len + 1);
    if (p is null) return null;
    if (len > 0) memcpy(p, src, len);
    p[len] = '\0';
    if (outLen !is null) *outLen = len;
    return p;
}
