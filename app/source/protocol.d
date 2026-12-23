// Shared WebSocket protocol helpers for the D app: constants, JSON parsing and
// serialization, request IDs, binary frames, and URL parsing.
// Mirrored against web/src/protocol.ts. Keep constants in sync.

module protocol;

import buffers;
import core.stdc.stdlib : free;
import core.stdc.string : memset;

enum {
    PROTOCOL_VERSION = 1,
    WS_PATH = "/ws/app",
}

enum size_t REGISTRATION_TIMEOUT_MS = 5000;
enum size_t HEARTBEAT_INTERVAL_MS = 20000;
enum size_t HEARTBEAT_TIMEOUT_MS = 60000;
enum size_t MAX_CONTROL_MESSAGE_BYTES = 262144;
enum size_t MAX_BINARY_PAYLOAD_BYTES = 65536;
enum size_t MAX_REQUEST_BODY_BYTES = 33554432;
enum size_t MAX_HEADER_COUNT = 128;
enum size_t MAX_HEADER_BYTES = 65536;
enum size_t RESPONSE_HEADER_TIMEOUT_MS = 120000;
enum size_t MAX_PENDING_REQUESTS_PER_APP = 64;
enum size_t MAX_STREAM_BUFFER_BYTES_PER_REQUEST = 4194304;
enum size_t MAX_OUTBOUND_WS_QUEUE_BYTES = 4194304;
enum size_t REQUEST_ID_BYTES = 16;
enum size_t REQUEST_ID_HEX_CHARS = 32;

enum ushort CLOSE_NORMAL = 1000;
enum ushort CLOSE_GOING_AWAY = 1001;
enum ushort CLOSE_BAD_MESSAGE = 4400;
enum ushort CLOSE_BAD_KEY = 4401;
enum ushort CLOSE_DUPLICATE_TOKEN = 4409;

// ---------- Request ID helpers ----------

bool isValidHexId(const(char)* s, size_t len) {
    if (s is null || len != REQUEST_ID_HEX_CHARS) return false;
    for (size_t i = 0; i < len; i++) {
        char c = s[i];
        bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
        if (!ok) return false;
    }
    return true;
}

int hexVal(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}

bool hexIdToBytes(const(char)* hex, size_t len, ubyte* out16) {
    if (!isValidHexId(hex, len) || out16 is null) return false;
    for (size_t i = 0; i < REQUEST_ID_BYTES; i++) {
        int hi = hexVal(hex[i * 2]);
        int lo = hexVal(hex[i * 2 + 1]);
        if (hi < 0 || lo < 0) return false;
        out16[i] = cast(ubyte)((hi << 4) | lo);
    }
    return true;
}

void bytesToHexId(const(ubyte)* id, char* out33) {
    static immutable char[16] digits = "0123456789abcdef";
    for (size_t i = 0; i < REQUEST_ID_BYTES; i++) {
        out33[i * 2] = digits[id[i] >> 4];
        out33[i * 2 + 1] = digits[id[i] & 0x0F];
    }
    out33[32] = '\0';
}

bool idEquals(const(ubyte)* a, const(ubyte)* b) {
    return bytesEqual(a, b, REQUEST_ID_BYTES);
}

// ---------- JSON document model / parser ----------

enum JsonKind {
    J_NULL = 0,
    J_BOOL,
    J_NUM,
    J_STR,
    J_ARR,
    J_OBJ,
}
// Expose members unqualified for betterC ergonomics.
alias J_NULL = JsonKind.J_NULL;
alias J_BOOL = JsonKind.J_BOOL;
alias J_NUM = JsonKind.J_NUM;
alias J_STR = JsonKind.J_STR;
alias J_ARR = JsonKind.J_ARR;
alias J_OBJ = JsonKind.J_OBJ;

struct JsonNode {
    JsonKind kind;
    bool boolean;
    bool isInt;
    long num;
    size_t strOff;
    size_t strLen;
    size_t keyOff;
    size_t keyLen;
    int firstChild;
    int nextSibling;
    int childCount;
}

struct JsonDoc {
    JsonNode* nodes;
    int nodeCount;
    int nodeCap;
    ByteBuffer strings;
    bool failed;
    const(char)* err;
}

bool jdocInit(JsonDoc* d, int nodeCap = 1024) {
    memset(d, 0, JsonDoc.sizeof);
    d.nodes = cast(JsonNode*) xmalloc(cast(size_t) nodeCap * JsonNode.sizeof);
    if (d.nodes is null) return false;
    d.nodeCap = nodeCap;
    d.strings.init();
    return true;
}

void jdocFree(JsonDoc* d) {
    if (d.nodes !is null) {
        free(d.nodes);
        d.nodes = null;
    }
    d.strings.freeBuffer();
}

void jdocReset(JsonDoc* d) {
    d.nodeCount = 0;
    d.strings.clear();
    d.failed = false;
    d.err = null;
}

const(char)* jstrPtr(JsonDoc* d, const(JsonNode)* n) {
    if (n.strLen == 0) return "";
    return cast(const(char)*)(d.strings.data + n.strOff);
}

const(char)* jkeyPtr(JsonDoc* d, const(JsonNode)* n) {
    if (n.keyLen == 0) return "";
    return cast(const(char)*)(d.strings.data + n.keyOff);
}

Str jstr(JsonDoc* d, const(JsonNode)* n) {
    return strOf(jstrPtr(d, n), n.strLen);
}

struct JsonParser {
    JsonDoc* doc;
    const(char)* p;
    const(char)* end;
    const(char)* err;
    bool failed;
    int depthMax;
}

void jpFail(JsonParser* jp, const(char)* msg) {
    if (!jp.failed) {
        jp.failed = true;
        jp.err = msg;
    }
}

void jpSkipWs(JsonParser* jp) {
    while (jp.p < jp.end) {
        char c = *jp.p;
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') jp.p++;
        else break;
    }
}

int jpNewNode(JsonParser* jp, JsonKind kind) {
    JsonDoc* d = jp.doc;
    if (d.nodeCount >= d.nodeCap) {
        jpFail(jp, "too many json nodes");
        return -1;
    }
    int idx = d.nodeCount++;
    JsonNode* n = &d.nodes[idx];
    memset(n, 0, JsonNode.sizeof);
    n.kind = kind;
    n.firstChild = -1;
    n.nextSibling = -1;
    return idx;
}

bool jpAppendArena(JsonDoc* d, const(char)* data, size_t len, size_t* outOff) {
    if (!d.strings.append(data, len)) return false;
    *outOff = d.strings.len - len;
    return true;
}

int jpParseString(JsonParser* jp, size_t* outOff, size_t* outLen) {
    if (jp.failed) return 0;
    if (jp.p >= jp.end || *jp.p != '"') {
        jpFail(jp, "expected string");
        return 0;
    }
    jp.p++;
    size_t start = jp.doc.strings.len;
    while (jp.p < jp.end) {
        ubyte c = cast(ubyte) *jp.p;
        if (c == '"') {
            jp.p++;
            *outOff = start;
            *outLen = jp.doc.strings.len - start;
            return 1;
        }
        if (c == '\\') {
            jp.p++;
            if (jp.p >= jp.end) {
                jpFail(jp, "unterminated escape");
                return 0;
            }
            char esc = *jp.p++;
            char simple = 0;
            switch (esc) {
                case '"': simple = '"'; break;
                case '\\': simple = '\\'; break;
                case '/': simple = '/'; break;
                case 'b': simple = '\b'; break;
                case 'f': simple = '\f'; break;
                case 'n': simple = '\n'; break;
                case 'r': simple = '\r'; break;
                case 't': simple = '\t'; break;
                case 'u': {
                    uint code = 0;
                    for (int k = 0; k < 4; k++) {
                        if (jp.p >= jp.end) {
                            jpFail(jp, "invalid unicode escape");
                            return 0;
                        }
                        int hv = hexVal(*jp.p++);
                        if (hv < 0) {
                            jpFail(jp, "invalid unicode escape");
                            return 0;
                        }
                        code = (code << 4) | cast(uint) hv;
                    }
                    // Handle UTF-16 surrogate pairs.
                    if (code >= 0xD800 && code <= 0xDBFF) {
                        if (jp.p + 1 < jp.end && jp.p[0] == '\\' && jp.p[1] == 'u') {
                            const(char)* save = jp.p;
                            jp.p += 2;
                            uint low = 0;
                            bool ok = true;
                            for (int k = 0; k < 4; k++) {
                                if (jp.p >= jp.end) { ok = false; break; }
                                int hv = hexVal(*jp.p++);
                                if (hv < 0) { ok = false; break; }
                                low = (low << 4) | cast(uint) hv;
                            }
                            if (ok && low >= 0xDC00 && low <= 0xDFFF) {
                                code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
                            } else {
                                jp.p = save;
                                code = 0xFFFD;
                            }
                        } else {
                            code = 0xFFFD;
                        }
                    } else if (code >= 0xDC00 && code <= 0xDFFF) {
                        code = 0xFFFD;
                    }
                    ubyte[4] utf8;
                    size_t n = 0;
                    if (code < 0x80) {
                        utf8[0] = cast(ubyte) code;
                        n = 1;
                    } else if (code < 0x800) {
                        utf8[0] = cast(ubyte)(0xC0 | (code >> 6));
                        utf8[1] = cast(ubyte)(0x80 | (code & 0x3F));
                        n = 2;
                    } else if (code < 0x10000) {
                        utf8[0] = cast(ubyte)(0xE0 | (code >> 12));
                        utf8[1] = cast(ubyte)(0x80 | ((code >> 6) & 0x3F));
                        utf8[2] = cast(ubyte)(0x80 | (code & 0x3F));
                        n = 3;
                    } else {
                        utf8[0] = cast(ubyte)(0xF0 | (code >> 18));
                        utf8[1] = cast(ubyte)(0x80 | ((code >> 12) & 0x3F));
                        utf8[2] = cast(ubyte)(0x80 | ((code >> 6) & 0x3F));
                        utf8[3] = cast(ubyte)(0x80 | (code & 0x3F));
                        n = 4;
                    }
                    if (!jp.doc.strings.append(utf8.ptr, n)) {
                        jpFail(jp, "out of memory");
                        return 0;
                    }
                    continue;
                }
                default:
                    jpFail(jp, "invalid escape");
                    return 0;
            }
            if (!jp.doc.strings.appendByte(cast(ubyte) simple)) {
                jpFail(jp, "out of memory");
                return 0;
            }
            continue;
        }
        if (c < 0x20) {
            jpFail(jp, "control character in string");
            return 0;
        }
        if (!jp.doc.strings.appendByte(c)) {
            jpFail(jp, "out of memory");
            return 0;
        }
        jp.p++;
    }
    jpFail(jp, "unterminated string");
    return 0;
}

int jpParseValue(JsonParser* jp, int depth);

int jpParseObject(JsonParser* jp, int depth) {
    int idx = jpNewNode(jp, J_OBJ);
    if (idx < 0) return -1;
    jp.p++; // '{'
    jpSkipWs(jp);
    if (jp.p < jp.end && *jp.p == '}') {
        jp.p++;
        return idx;
    }
    int lastChild = -1;
    while (!jp.failed) {
        jpSkipWs(jp);
        size_t keyOff = 0, keyLen = 0;
        if (!jpParseString(jp, &keyOff, &keyLen)) return -1;
        jpSkipWs(jp);
        if (jp.p >= jp.end || *jp.p != ':') {
            jpFail(jp, "expected ':'");
            return -1;
        }
        jp.p++;
        int val = jpParseValue(jp, depth + 1);
        if (val < 0) return -1;
        jp.doc.nodes[val].keyOff = keyOff;
        jp.doc.nodes[val].keyLen = keyLen;
        JsonNode* obj = &jp.doc.nodes[idx];
        if (obj.firstChild < 0) {
            obj.firstChild = val;
        } else {
            jp.doc.nodes[lastChild].nextSibling = val;
        }
        lastChild = val;
        obj.childCount++;
        jpSkipWs(jp);
        if (jp.p >= jp.end) {
            jpFail(jp, "unterminated object");
            return -1;
        }
        char c = *jp.p++;
        if (c == ',') continue;
        if (c == '}') return idx;
        jpFail(jp, "expected ',' or '}'");
        return -1;
    }
    return -1;
}

int jpParseArray(JsonParser* jp, int depth) {
    int idx = jpNewNode(jp, J_ARR);
    if (idx < 0) return -1;
    jp.p++; // '['
    jpSkipWs(jp);
    if (jp.p < jp.end && *jp.p == ']') {
        jp.p++;
        return idx;
    }
    int lastChild = -1;
    while (!jp.failed) {
        int val = jpParseValue(jp, depth + 1);
        if (val < 0) return -1;
        JsonNode* arr = &jp.doc.nodes[idx];
        if (arr.firstChild < 0) {
            arr.firstChild = val;
        } else {
            jp.doc.nodes[lastChild].nextSibling = val;
        }
        lastChild = val;
        arr.childCount++;
        jpSkipWs(jp);
        if (jp.p >= jp.end) {
            jpFail(jp, "unterminated array");
            return -1;
        }
        char c = *jp.p++;
        if (c == ',') continue;
        if (c == ']') return idx;
        jpFail(jp, "expected ',' or ']'");
        return -1;
    }
    return -1;
}

int jpParseNumber(JsonParser* jp) {
    int idx = jpNewNode(jp, J_NUM);
    if (idx < 0) return -1;
    JsonNode* n = &jp.doc.nodes[idx];
    bool neg = false;
    if (jp.p < jp.end && *jp.p == '-') {
        neg = true;
        jp.p++;
    }
    if (jp.p >= jp.end || *jp.p < '0' || *jp.p > '9') {
        jpFail(jp, "invalid number");
        return -1;
    }
    ulong val = 0;
    bool overflow = false;
    while (jp.p < jp.end && *jp.p >= '0' && *jp.p <= '9') {
        uint d = cast(uint)(*jp.p - '0');
        if (val > (ulong.max - d) / 10) overflow = true;
        else val = val * 10 + d;
        jp.p++;
    }
    bool isInt = true;
    if (jp.p < jp.end && *jp.p == '.') {
        isInt = false;
        jp.p++;
        if (jp.p >= jp.end || *jp.p < '0' || *jp.p > '9') {
            jpFail(jp, "invalid number");
            return -1;
        }
        while (jp.p < jp.end && *jp.p >= '0' && *jp.p <= '9') jp.p++;
    }
    if (jp.p < jp.end && (*jp.p == 'e' || *jp.p == 'E')) {
        isInt = false;
        jp.p++;
        if (jp.p < jp.end && (*jp.p == '+' || *jp.p == '-')) jp.p++;
        if (jp.p >= jp.end || *jp.p < '0' || *jp.p > '9') {
            jpFail(jp, "invalid number");
            return -1;
        }
        while (jp.p < jp.end && *jp.p >= '0' && *jp.p <= '9') jp.p++;
    }
    n.isInt = isInt;
    if (isInt && !overflow) {
        long signedVal = cast(long) val;
        if (neg) {
            if (val > cast(ulong) long.min) overflow = true;
            else signedVal = -signedVal;
        } else if (val > cast(ulong) long.max) {
            overflow = true;
        }
        n.num = overflow ? 0 : signedVal;
    }
    return idx;
}

int jpParseValue(JsonParser* jp, int depth) {
    if (jp.failed) return -1;
    if (depth > 16) {
        jpFail(jp, "json too deeply nested");
        return -1;
    }
    jpSkipWs(jp);
    if (jp.p >= jp.end) {
        jpFail(jp, "unexpected end of json");
        return -1;
    }
    char c = *jp.p;
    if (c == '{') return jpParseObject(jp, depth);
    if (c == '[') return jpParseArray(jp, depth);
    if (c == '"') {
        int idx = jpNewNode(jp, J_STR);
        if (idx < 0) return -1;
        size_t off = 0, len = 0;
        if (!jpParseString(jp, &off, &len)) return -1;
        JsonNode* n = &jp.doc.nodes[idx];
        n.strOff = off;
        n.strLen = len;
        return idx;
    }
    if (c == 't' && jp.end - jp.p >= 4 && jp.p[1] == 'r' && jp.p[2] == 'u' && jp.p[3] == 'e') {
        int idx = jpNewNode(jp, J_BOOL);
        if (idx < 0) return -1;
        jp.doc.nodes[idx].boolean = true;
        jp.p += 4;
        return idx;
    }
    if (c == 'f' && jp.end - jp.p >= 5 && jp.p[1] == 'a' && jp.p[2] == 'l' && jp.p[3] == 's' && jp.p[4] == 'e') {
        int idx = jpNewNode(jp, J_BOOL);
        if (idx < 0) return -1;
        jp.doc.nodes[idx].boolean = false;
        jp.p += 5;
        return idx;
    }
    if (c == 'n' && jp.end - jp.p >= 4 && jp.p[1] == 'u' && jp.p[2] == 'l' && jp.p[3] == 'l') {
        int idx = jpNewNode(jp, J_NULL);
        if (idx < 0) return -1;
        jp.p += 4;
        return idx;
    }
    if (c == '-' || (c >= '0' && c <= '9')) return jpParseNumber(jp);
    jpFail(jp, "unexpected token");
    return -1;
}

// Parse a JSON text into doc. Returns root node index or -1 on failure.
int jsonParse(JsonDoc* d, const(char)* text, size_t len) {
    jdocReset(d);
    JsonParser jp;
    jp.doc = d;
    jp.p = text;
    jp.end = text + len;
    jp.err = null;
    jp.failed = false;
    jp.depthMax = 16;
    int root = jpParseValue(&jp, 0);
    if (root >= 0) {
        jpSkipWs(&jp);
        if (jp.p != jp.end) {
            jpFail(&jp, "trailing characters after json");
            root = -1;
        }
    }
    if (root < 0) {
        d.failed = true;
        d.err = jp.err is null ? "invalid json" : jp.err;
        return -1;
    }
    return root;
}

// Find a member by key in an object node. Returns node index or -1.
int jsonFindMember(JsonDoc* d, int objIdx, const(char)* key, size_t keyLen) {
    if (objIdx < 0 || objIdx >= d.nodeCount) return -1;
    JsonNode* obj = &d.nodes[objIdx];
    if (obj.kind != J_OBJ) return -1;
    int child = obj.firstChild;
    while (child >= 0) {
        JsonNode* c = &d.nodes[child];
        if (c.keyLen == keyLen) {
            bool eq = true;
            const(char)* kp = jkeyPtr(d, c);
            for (size_t i = 0; i < keyLen; i++) {
                if (kp[i] != key[i]) { eq = false; break; }
            }
            if (eq) return child;
        }
        child = c.nextSibling;
    }
    return -1;
}

int jsonFindMemberC(JsonDoc* d, int objIdx, const(char)* key) {
    return jsonFindMember(d, objIdx, key, cstrlen(key));
}

bool jsonGetString(JsonDoc* d, int nodeIdx, Str* out_) {
    if (nodeIdx < 0 || nodeIdx >= d.nodeCount) return false;
    JsonNode* n = &d.nodes[nodeIdx];
    if (n.kind != J_STR) return false;
    *out_ =  jstr(d, n);
    return true;
}

bool jsonGetInt(JsonDoc* d, int nodeIdx, long* out_) {
    if (nodeIdx < 0 || nodeIdx >= d.nodeCount) return false;
    JsonNode* n = &d.nodes[nodeIdx];
    if (n.kind != J_NUM || !n.isInt) return false;
    *out_ =  n.num;
    return true;
}

bool jsonGetBool(JsonDoc* d, int nodeIdx, bool* out_) {
    if (nodeIdx < 0 || nodeIdx >= d.nodeCount) return false;
    JsonNode* n = &d.nodes[nodeIdx];
    if (n.kind != J_BOOL) return false;
    *out_ =  n.boolean;
    return true;
}

// ---------- JSON serialization helpers ----------

bool jsonAppendEscaped(ByteBuffer* b, const(char)* s, size_t len) {
    if (!b.appendByte('"')) return false;
    static immutable char[16] hexDig = "0123456789abcdef";
    for (size_t i = 0; i < len; i++) {
        ubyte c = cast(ubyte) s[i];
        if (c == '"') {
            if (!b.appendC("\\\"")) return false;
        } else if (c == '\\') {
            if (!b.appendC("\\\\")) return false;
        } else if (c == '\b') {
            if (!b.appendC("\\b")) return false;
        } else if (c == '\f') {
            if (!b.appendC("\\f")) return false;
        } else if (c == '\n') {
            if (!b.appendC("\\n")) return false;
        } else if (c == '\r') {
            if (!b.appendC("\\r")) return false;
        } else if (c == '\t') {
            if (!b.appendC("\\t")) return false;
        } else if (c < 0x20) {
            char[6] esc;
            esc[0] = '\\';
            esc[1] = 'u';
            esc[2] = '0';
            esc[3] = '0';
            esc[4] = hexDig[c >> 4];
            esc[5] = hexDig[c & 0x0F];
            if (!b.append(esc.ptr, 6)) return false;
        } else {
            if (!b.appendByte(c)) return false;
        }
    }
    return b.appendByte('"');
}

bool jsonAppendEscapedC(ByteBuffer* b, const(char)* s) {
    return jsonAppendEscaped(b, s, cstrlen(s));
}

bool jsonAppendInt(ByteBuffer* b, long v) {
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
    return b.append(buf.ptr + pos, 32 - cast(size_t) pos);
}

bool buildRegisterMessage(ByteBuffer* out_, Str connectionKey, Str requestToken) {
    out_.clear();
    if (!out_.appendC("{\"type\":\"register\",\"protocol\":1,\"connectionKey\":")) return false;
    if (!jsonAppendEscaped(out_, connectionKey.ptr, connectionKey.len)) return false;
    if (!out_.appendC(",\"requestToken\":")) return false;
    if (!jsonAppendEscaped(out_, requestToken.ptr, requestToken.len)) return false;
    return out_.appendByte('}');
}

bool buildPongMessage(ByteBuffer* out_) {
    out_.clear();
    return out_.appendC("{\"type\":\"pong\"}");
}

bool buildResponseEndMessage(ByteBuffer* out_, const(char)* idHex, bool canceled) {
    out_.clear();
    if (!out_.appendC("{\"type\":\"response_end\",\"id\":\"")) return false;
    if (!out_.append(idHex, REQUEST_ID_HEX_CHARS)) return false;
    if (!out_.appendByte('"')) return false;
    if (canceled) {
        if (!out_.appendC(",\"canceled\":true")) return false;
    }
    return out_.appendByte('}');
}

bool buildResponseErrorMessage(ByteBuffer* out_, const(char)* idHex, int status, const(char)* code, const(char)* message) {
    out_.clear();
    if (!out_.appendC("{\"type\":\"response_error\",\"id\":\"")) return false;
    if (!out_.append(idHex, REQUEST_ID_HEX_CHARS)) return false;
    if (!out_.appendC("\",\"status\":")) return false;
    if (!jsonAppendInt(out_, status)) return false;
    if (!out_.appendC(",\"code\":")) return false;
    if (!jsonAppendEscapedC(out_, code)) return false;
    if (!out_.appendC(",\"message\":")) return false;
    if (!jsonAppendEscapedC(out_, message)) return false;
    return out_.appendByte('}');
}

// ---------- URL parsing ----------

struct ParsedUrl {
    bool secure;
    const(char)* host;
    size_t hostLen;
    ushort port;
    const(char)* path;
    size_t pathLen;
    const(char)* query;
    size_t queryLen;
}

bool parseHttpUrl(const(char)* s, size_t len, ParsedUrl* out_) {
    if (s is null || len == 0 || out_ is null) return false;
    for (size_t i = 0; i < len; i++) {
        ubyte c = cast(ubyte) s[i];
        if (c < 0x20 || c == 0x7F) return false;
    }
    size_t pos = 0;
    bool secure = false;
    if (len >= 7 && asciiEqualIgnoreCase(s, 7, "http://", 7)) {
        pos = 7;
        secure = false;
    } else if (len >= 8 && asciiEqualIgnoreCase(s, 8, "https://", 8)) {
        pos = 8;
        secure = true;
    } else {
        return false;
    }
    if (pos >= len) return false;
    size_t hostStart = pos;
    size_t hostEnd = 0;
    ushort port = secure ? 443 : 80;
    bool hasPort = false;
    if (s[pos] == '[') {
        pos++;
        hostStart = pos;
        size_t close = hostStart;
        while (close < len && s[close] != ']') close++;
        if (close >= len || close == hostStart) return false;
        hostEnd = close;
        pos = close + 1;
        if (pos < len && s[pos] == ':') {
            pos++;
            hasPort = true;
        }
    } else {
        hostEnd = pos;
        while (hostEnd < len) {
            char c = s[hostEnd];
            if (c == ':' || c == '/' || c == '?' || c == '#') break;
            hostEnd++;
        }
        if (hostEnd == hostStart) return false;
        pos = hostEnd;
        if (pos < len && s[pos] == ':') {
            pos++;
            hasPort = true;
        }
    }
    if (hasPort) {
        size_t pstart = pos;
        uint pval = 0;
        while (pos < len && s[pos] >= '0' && s[pos] <= '9') {
            pval = pval * 10 + cast(uint)(s[pos] - '0');
            if (pval > 65535) return false;
            pos++;
        }
        if (pos == pstart || pval == 0) return false;
        port = cast(ushort) pval;
    }
    if (pos < len && s[pos] != '/' && s[pos] != '?' && s[pos] != '#') return false;
    const(char)* pathPtr = s + pos;
    size_t pathLen = 0;
    if (pos < len && s[pos] == '/') {
        while (pos < len && s[pos] != '?' && s[pos] != '#') {
            pathLen++;
            pos++;
        }
    }
    const(char)* queryPtr = s + pos;
    size_t queryLen = 0;
    if (pos < len && s[pos] == '?') {
        queryPtr = s + pos;
        while (pos < len && s[pos] != '#') {
            queryLen++;
            pos++;
        }
    }
    // Ignore fragment (pos at '#' or end).
    out_.secure = secure;
    out_.host = s + hostStart;
    out_.hostLen = hostEnd - hostStart;
    out_.port = port;
    out_.path = pathPtr;
    out_.pathLen = pathLen;
    out_.query = queryPtr;
    out_.queryLen = queryLen;
    return true;
}

// Convenience for validating that a URL is an http(s) URL and has a host.
bool isHttpUrl(Str s) {
    ParsedUrl u;
    return parseHttpUrl(s.ptr, s.len, &u);
}

bool hasControlChars(const(char)* s, size_t len) {
    for (size_t i = 0; i < len; i++) {
        ubyte c = cast(ubyte) s[i];
        if (c < 0x20 || c == 0x7F) return true;
    }
    return false;
}

bool hasWhitespace(const(char)* s, size_t len) {
    for (size_t i = 0; i < len; i++) {
        char c = s[i];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\v' || c == '\f') return true;
    }
    return false;
}
