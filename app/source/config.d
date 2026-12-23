// config.ini path resolution, first-run template creation, parsing, validation.

module config;

import buffers;
import protocol;
import win32_defs;
import core.stdc.stdlib : free;

enum ConfigLoadStatus {
    CFG_OK,
    CFG_TEMPLATE_CREATED,
    CFG_ERROR,
}

struct Config {
    Str url;
    Str connectionKey;
    Str requestToken;
    Str localUrl;
    Str localToken;
    char* fileBuf;
    size_t fileSize;
}

static immutable char[] CONFIG_TEMPLATE =
    "; Fill in these values, save the file, then start the app again.\r\nURL=\r\nCONNECTION_KEY=\r\nREQUEST_TOKEN=\r\nLOCAL_URL=\r\nLOCAL_TOKEN=\r\n";

void configZero(Config* c) {
    import core.stdc.string : memset;
    memset(c, 0, Config.sizeof);
}

// Build the absolute path to config.ini next to the executable.
// Caller frees the returned buffer.
ushort* buildConfigPath() {
    enum size_t cap = 32768;
    ushort* buf = cast(ushort*) xmalloc(cap * 2);
    if (buf is null) return null;
    DWORD n = GetModuleFileNameW(null, buf, cast(DWORD) cap);
    if (n == 0 || n >= cap) {
        free(buf);
        return null;
    }
    size_t lastSep = cast(size_t) -1;
    for (size_t i = 0; i < cast(size_t) n; i++) {
        if (buf[i] == '\\' || buf[i] == '/') lastSep = i;
    }
    if (lastSep == cast(size_t) -1) {
        free(buf);
        return null;
    }
    static immutable ushort[11] name = ['c','o','n','f','i','g','.','i','n','i', 0];
    size_t pos = lastSep + 1;
    if (pos + 11 > cap) {
        free(buf);
        return null;
    }
    for (size_t i = 0; i < 11; i++) buf[pos + i] = name[i];
    return buf;
}

bool writeTemplateFile(const(ushort)* path) {
    HANDLE h = CreateFileW(path, GENERIC_WRITE, 0, null, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, null);
    if (h is null || h == INVALID_HANDLE_VALUE) {
        DWORD err = GetLastError();
        if (err == ERROR_FILE_EXISTS) {
            // Another process created it between the check and create; proceed to read it.
            return true;
        }
        printUIntErr("Error: could not create config.ini (Windows error ", err);
        return false;
    }
    const(char)* tpl = CONFIG_TEMPLATE.ptr;
    size_t len = cstrlen(tpl);
    size_t off = 0;
    bool ok = true;
    while (off < len) {
        DWORD wrote = 0;
        DWORD chunk = cast(DWORD)(len - off);
        if (!WriteFile(h, tpl + off, chunk, &wrote, null) || wrote == 0) {
            ok = false;
            break;
        }
        off += wrote;
    }
    if (ok) FlushFileBuffers(h);
    CloseHandle(h);
    if (!ok) {
        errLine("Error: could not write config.ini.");
        return false;
    }
    return true;
}

void printUIntErr(const(char)* prefix, ulong v) {
    errStr(prefix, cstrlen(prefix));
    char[24] buf;
    int pos = 24;
    if (v == 0) {
        pos--;
        buf[pos] = '0';
    } else {
        while (v > 0 && pos > 0) {
            pos--;
            buf[pos] = cast(char)('0' + (v % 10));
            v /= 10;
        }
    }
    errStr(buf.ptr + pos, 24 - cast(size_t) pos);
    errStr("\r\n", 2);
}

// Read config.ini into a malloc'd buffer. Returns false after printing an error.
bool readConfigFile(const(ushort)* path, char** outBuf, size_t* outSize) {
    HANDLE h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, null,
                           OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
    if (h is null || h == INVALID_HANDLE_VALUE) {
        DWORD err = GetLastError();
        printUIntErr("Error: could not open config.ini (Windows error ", err);
        return false;
    }
    long fileSize = 0;
    if (!GetFileSizeEx(h, &fileSize)) {
        CloseHandle(h);
        errLine("Error: could not read config.ini size.");
        return false;
    }
    if (fileSize < 0 || fileSize > 65536) {
        CloseHandle(h);
        errLine("Error: config.ini is too large (maximum 65536 bytes).");
        return false;
    }
    size_t size = cast(size_t) fileSize;
    char* buf = cast(char*) xmalloc(size + 1);
    if (buf is null) {
        CloseHandle(h);
        errLine("Error: out of memory reading config.ini.");
        return false;
    }
    size_t total = 0;
    while (total < size) {
        DWORD chunk = cast(DWORD)(size - total > 65536 ? 65536 : size - total);
        DWORD got = 0;
        if (!ReadFile(h, buf + total, chunk, &got, null)) {
            CloseHandle(h);
            free(buf);
            errLine("Error: could not read config.ini.");
            return false;
        }
        if (got == 0) break;
        total += got;
    }
    CloseHandle(h);
    buf[total] = '\0';
    *outBuf = buf;
    *outSize = total;
    return true;
}

struct FieldSlot {
    Str* target;
    const(char)* name;
    size_t nameLen;
    bool seen;
}

bool keyIs(const(char)* key, size_t len, const(char)* name) {
    size_t nlen = cstrlen(name);
    return asciiEqualIgnoreCase(key, len, name, nlen);
}

void trimSpacesTabs(const(char)** p, size_t* len) {
    const(char)* s = *p;
    size_t n = *len;
    while (n > 0 && (s[0] == ' ' || s[0] == '\t')) {
        s++;
        n--;
    }
    while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\t')) n--;
    *p = s;
    *len = n;
}

void reportFieldError(const(char)* fieldName, const(char)* reason) {
    errStr("  ", 2);
    errStr(fieldName, cstrlen(fieldName));
    errStr(": ", 2);
    errLine(reason);
}

ConfigLoadStatus configLoad(Config* cfg) {
    configZero(cfg);
    ushort* path = buildConfigPath();
    if (path is null) {
        errLine("Error: could not determine the executable directory.");
        return ConfigLoadStatus.CFG_ERROR;
    }

    DWORD attrs = GetFileAttributesW(path);
    bool exists = attrs != INVALID_FILE_ATTRIBUTES;
    if (!exists) {
        DWORD err = GetLastError();
        if (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) {
            if (!writeTemplateFile(path)) {
                free(path);
                return ConfigLoadStatus.CFG_ERROR;
            }
            free(path);
            outLine("config.ini was created next to app.exe.");
            outLine("Fill in the required values, save the file, and start the app again.");
            return ConfigLoadStatus.CFG_TEMPLATE_CREATED;
        }
        printUIntErr("Error: could not access config.ini (Windows error ", err);
        free(path);
        return ConfigLoadStatus.CFG_ERROR;
    }
    if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        free(path);
        errLine("Error: config.ini is a directory, expected a file.");
        return ConfigLoadStatus.CFG_ERROR;
    }

    char* buf = null;
    size_t size = 0;
    if (!readConfigFile(path, &buf, &size)) {
        free(path);
        return ConfigLoadStatus.CFG_ERROR;
    }
    free(path);

    FieldSlot[5] slots;
    slots[0].target = &cfg.url;
    slots[0].name = "URL";
    slots[1].target = &cfg.connectionKey;
    slots[1].name = "CONNECTION_KEY";
    slots[2].target = &cfg.requestToken;
    slots[2].name = "REQUEST_TOKEN";
    slots[3].target = &cfg.localUrl;
    slots[3].name = "LOCAL_URL";
    slots[4].target = &cfg.localToken;
    slots[4].name = "LOCAL_TOKEN";
    for (size_t i = 0; i < 5; i++) {
        slots[i].nameLen = cstrlen(slots[i].name);
        slots[i].seen = false;
    }

    bool anyError = false;
    bool headerPrinted = false;

    // Emit a validation error, printing the header once.
    // (D has no closures in betterC; handled inline with small helper below.)
    size_t i = 0;
    if (size >= 3 && cast(ubyte) buf[0] == 0xEF && cast(ubyte) buf[1] == 0xBB && cast(ubyte) buf[2] == 0xBF) {
        i = 3;
    }
    int lineNo = 0;
    while (i < size) {
        lineNo++;
        size_t lineStart = i;
        while (i < size && buf[i] != '\n') i++;
        size_t lineEnd = i;
        if (i < size && buf[i] == '\n') i++;
        if (lineEnd > lineStart && buf[lineEnd - 1] == '\r') lineEnd--;
        const(char)* lp = buf + lineStart;
        size_t ll = lineEnd - lineStart;
        trimSpacesTabs(&lp, &ll);
        if (ll == 0) continue;
        if (lp[0] == ';' || lp[0] == '#') continue;

        size_t eq = 0;
        while (eq < ll && lp[eq] != '=') eq++;
        if (eq == ll) {
            if (!headerPrinted) {
                errLine("Invalid configuration in config.ini:");
                headerPrinted = true;
            }
            errStr("  line ", 7);
            char[16] numBuf;
            int np = 16;
            int ln = lineNo;
            if (ln == 0) { np--; numBuf[np] = '0'; }
            else while (ln > 0 && np > 0) { np--; numBuf[np] = cast(char)('0' + (ln % 10)); ln /= 10; }
            errStr(numBuf.ptr + np, 16 - cast(size_t) np);
            errLine(": expected KEY=VALUE");
            anyError = true;
            continue;
        }
        const(char)* key = lp;
        size_t keyLen = eq;
        trimSpacesTabs(&key, &keyLen);
        const(char)* val = lp + eq + 1;
        size_t valLen = ll - eq - 1;
        trimSpacesTabs(&val, &valLen);

        int slotIdx = -1;
        for (size_t s = 0; s < 5; s++) {
            if (keyIs(key, keyLen, slots[s].name)) {
                slotIdx = cast(int) s;
                break;
            }
        }
        if (slotIdx < 0) {
            // Warn and ignore unknown keys; sanitize the printed key.
            errStr("Warning: ignoring unknown config.ini key: ", 40);
            size_t show = keyLen > 64 ? 64 : keyLen;
            for (size_t k = 0; k < show; k++) {
                char c = key[k];
                if (c < 0x20 || c >= 0x7F) c = '?';
                errStr(&c, 1);
            }
            errStr("\r\n", 2);
            continue;
        }
        if (slots[slotIdx].seen) {
            if (!headerPrinted) {
                errLine("Invalid configuration in config.ini:");
                headerPrinted = true;
            }
            reportFieldError(slots[slotIdx].name, "duplicate key");
            anyError = true;
            continue;
        }
        slots[slotIdx].seen = true;
        *slots[slotIdx].target = strOf(val, valLen);
    }

    cfg.fileBuf = buf;
    cfg.fileSize = size;

    // Validate each required field, collecting all errors.
    for (size_t s = 0; s < 5; s++) {
        FieldSlot slot = slots[s];
        if (!slot.seen) {
            if (!headerPrinted) {
                errLine("Invalid configuration in config.ini:");
                headerPrinted = true;
            }
            reportFieldError(slot.name, "missing required field");
            anyError = true;
            continue;
        }
        Str v = *slot.target;
        if (v.len == 0) {
            if (!headerPrinted) {
                errLine("Invalid configuration in config.ini:");
                headerPrinted = true;
            }
            reportFieldError(slot.name, "must not be empty");
            anyError = true;
            continue;
        }
        if (hasControlChars(v.ptr, v.len)) {
            if (!headerPrinted) {
                errLine("Invalid configuration in config.ini:");
                headerPrinted = true;
            }
            reportFieldError(slot.name, "contains control characters");
            anyError = true;
            continue;
        }
        if (s == 0 || s == 3) {
            if (!isHttpUrl(v)) {
                if (!headerPrinted) {
                    errLine("Invalid configuration in config.ini:");
                    headerPrinted = true;
                }
                reportFieldError(slot.name, "must be an http:// or https:// URL");
                anyError = true;
                continue;
            }
        }
        if (s == 1 || s == 2) {
            if (hasWhitespace(v.ptr, v.len)) {
                if (!headerPrinted) {
                    errLine("Invalid configuration in config.ini:");
                    headerPrinted = true;
                }
                reportFieldError(slot.name, "must not contain whitespace");
                anyError = true;
                continue;
            }
        }
        if (s == 2 && v.len > 512) {
            if (!headerPrinted) {
                errLine("Invalid configuration in config.ini:");
                headerPrinted = true;
            }
            reportFieldError(slot.name, "must be at most 512 bytes");
            anyError = true;
            continue;
        }
    }

    if (anyError) {
        free(cfg.fileBuf);
        cfg.fileBuf = null;
        cfg.fileSize = 0;
        return ConfigLoadStatus.CFG_ERROR;
    }
    return ConfigLoadStatus.CFG_OK;
}
