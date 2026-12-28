#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>

static void log_msg(const char *fmt, ...) {
    char logpath[512];
    DWORD n = GetEnvironmentVariableA("RA2OL_SHIM_LOG", logpath, sizeof(logpath));
    const char *path = (n > 0 && n < sizeof(logpath))
        ? logpath
        : "Z:\\var\\log\\ra2ol\\shim_wrapper.log";
    FILE *f = fopen(path, "a");
    if (!f) {
        f = fopen("C:\\HTEsport\\Logs\\shim_wrapper.log", "a");
    }
    if (!f) return;
    SYSTEMTIME st;
    GetLocalTime(&st);
    fprintf(f, "[%04d-%02d-%02d %02d:%02d:%02d] ",
            st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fprintf(f, "\n");
    fclose(f);
}

static const char B64_ENC[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static char *b64_encode(const unsigned char *in, size_t len, size_t *out_len) {
    size_t olen = 4 * ((len + 2) / 3);
    char *out = (char *)malloc(olen + 1);
    if (!out) return NULL;
    size_t i = 0, j = 0;
    while (i < len) {
        unsigned int a = i < len ? in[i++] : 0;
        unsigned int b = i < len ? in[i++] : 0;
        unsigned int c = i < len ? in[i++] : 0;
        unsigned int triple = (a << 16) | (b << 8) | c;
        out[j++] = B64_ENC[(triple >> 18) & 0x3F];
        out[j++] = B64_ENC[(triple >> 12) & 0x3F];
        out[j++] = B64_ENC[(triple >> 6) & 0x3F];
        out[j++] = B64_ENC[triple & 0x3F];
    }
    size_t mod = len % 3;
    if (mod == 1) { out[olen - 1] = '='; out[olen - 2] = '='; }
    else if (mod == 2) { out[olen - 1] = '='; }
    out[olen] = '\0';
    if (out_len) *out_len = olen;
    return out;
}

static int b64_val(unsigned char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static unsigned char *b64_decode(const char *in, size_t len, size_t *out_len) {
    if (len == 0) { if (out_len) *out_len = 0; return NULL; }
    unsigned char *out = (unsigned char *)malloc((len / 4) * 3 + 4);
    if (!out) return NULL;
    size_t j = 0;
    int buf = 0, bits = 0;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)in[i];
        if (c == '=' || c == '\r' || c == '\n') continue;
        int v = b64_val(c);
        if (v < 0) continue;
        buf = (buf << 6) | v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[j++] = (unsigned char)((buf >> bits) & 0xFF);
        }
    }
    if (out_len) *out_len = j;
    return out;
}

static unsigned char *read_file_all(const char *path, size_t *out_len) {
    HANDLE h = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return NULL;
    DWORD sz = GetFileSize(h, NULL);
    if (sz == INVALID_FILE_SIZE) { CloseHandle(h); return NULL; }
    unsigned char *buf = (unsigned char *)malloc(sz + 1);
    if (!buf) { CloseHandle(h); return NULL; }
    DWORD rd = 0;
    if (sz > 0 && !ReadFile(h, buf, sz, &rd, NULL)) {
        free(buf);
        CloseHandle(h);
        return NULL;
    }
    buf[rd] = 0;
    CloseHandle(h);
    *out_len = rd;
    return buf;
}

static int write_file_all(const char *path, const unsigned char *data, size_t len) {
    HANDLE h = CreateFileA(path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    DWORD wr = 0;
    BOOL ok = WriteFile(h, data, (DWORD)len, &wr, NULL);
    CloseHandle(h);
    return ok && wr == len;
}

static int send_all(SOCKET s, const char *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        int n = send(s, buf + sent, (int)(len - sent), 0);
        if (n <= 0) return 0;
        sent += (size_t)n;
    }
    return 1;
}

static int recv_line(SOCKET s, char *buf, size_t cap) {
    size_t i = 0;
    while (i + 1 < cap) {
        char c;
        int n = recv(s, &c, 1, 0);
        if (n <= 0) return -1;
        buf[i++] = c;
        if (i >= 2 && buf[i - 2] == '\r' && buf[i - 1] == '\n') {
            buf[i - 2] = '\0';
            return (int)(i - 2);
        }
    }
    return -1;
}

static int recv_exact(SOCKET s, char *buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        int n = recv(s, buf + got, (int)(len - got), 0);
        if (n <= 0) return 0;
        got += (size_t)n;
    }
    return 1;
}

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} StrBuf;

static int sb_append(StrBuf *sb, const char *s, size_t n) {
    if (sb->len + n + 1 > sb->cap) {
        size_t ncap = sb->cap ? sb->cap * 2 : 4096;
        while (ncap < sb->len + n + 1) ncap *= 2;
        char *nd = (char *)realloc(sb->data, ncap);
        if (!nd) return 0;
        sb->data = nd;
        sb->cap = ncap;
    }
    memcpy(sb->data + sb->len, s, n);
    sb->len += n;
    sb->data[sb->len] = '\0';
    return 1;
}

static void sb_kv(StrBuf *sb, const char *k, const char *v, size_t vlen) {
    sb_append(sb, k, strlen(k));
    sb_append(sb, "=", 1);
    sb_append(sb, v, vlen);
    sb_append(sb, "\n", 1);
}

static int sb_resp_bulk(StrBuf *sb, const char *arg, size_t len) {
    char hdr[64];
    int hlen = snprintf(hdr, sizeof(hdr), "$%u\r\n", (unsigned)len);
    if (hlen <= 0) return 0;
    if (!sb_append(sb, hdr, (size_t)hlen)) return 0;
    if (!sb_append(sb, arg, len)) return 0;
    return sb_append(sb, "\r\n", 2);
}

static SOCKET redis_connect(const char *host, const char *port) {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host, port, &hints, &res) != 0 || !res) return INVALID_SOCKET;
    SOCKET s = INVALID_SOCKET;
    for (struct addrinfo *p = res; p != NULL; p = p->ai_next) {
        s = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        if (connect(s, p->ai_addr, (int)p->ai_addrlen) == 0) break;
        closesocket(s);
        s = INVALID_SOCKET;
    }
    freeaddrinfo(res);
    return s;
}

static int redis_auth(SOCKET s, const char *user, const char *pass) {
    if (!pass || pass[0] == '\0') return 1;

    StrBuf cmd = {0};
    int ok = 0;
    if (user && user[0] != '\0') {
        ok = sb_append(&cmd, "*3\r\n", 4)
          && sb_resp_bulk(&cmd, "AUTH", 4)
          && sb_resp_bulk(&cmd, user, strlen(user))
          && sb_resp_bulk(&cmd, pass, strlen(pass));
    } else {
        ok = sb_append(&cmd, "*2\r\n", 4)
          && sb_resp_bulk(&cmd, "AUTH", 4)
          && sb_resp_bulk(&cmd, pass, strlen(pass));
    }
    if (!ok || !send_all(s, cmd.data, cmd.len)) {
        free(cmd.data);
        log_msg("ERROR: failed to send Redis AUTH command");
        return 0;
    }
    free(cmd.data);

    char line[256];
    if (recv_line(s, line, sizeof(line)) < 0) {
        log_msg("ERROR: no response to Redis AUTH");
        return 0;
    }
    if (strncmp(line, "+OK", 3) != 0) {
        log_msg("ERROR: Redis AUTH rejected: %s", line);
        return 0;
    }
    return 1;
}

static SOCKET redis_connect_and_auth(const char *host, const char *port,
                                     const char *user, const char *pass) {
    SOCKET s = redis_connect(host, port);
    if (s == INVALID_SOCKET) return INVALID_SOCKET;
    if (!redis_auth(s, user, pass)) {
        closesocket(s);
        return INVALID_SOCKET;
    }
    return s;
}

static int redis_rpush(SOCKET s, const char *key, const char *val, size_t val_len) {
    char hdr[256];
    size_t klen = strlen(key);
    int hlen = snprintf(hdr, sizeof(hdr), "*3\r\n$5\r\nRPUSH\r\n$%u\r\n%s\r\n$%u\r\n",
                        (unsigned)klen, key, (unsigned)val_len);
    if (hlen <= 0 || (size_t)hlen >= sizeof(hdr)) return 0;
    if (!send_all(s, hdr, (size_t)hlen)) return 0;
    if (!send_all(s, val, val_len)) return 0;
    if (!send_all(s, "\r\n", 2)) return 0;
    char line[256];
    if (recv_line(s, line, sizeof(line)) < 0) return 0;
    if (line[0] != ':') {
        log_msg("ERROR: Redis RPUSH unexpected reply: %s", line);
        return 0;
    }
    return 1;
}

static char *redis_blpop(SOCKET s, const char *key, int timeout_sec, int *timed_out) {
    *timed_out = 0;
    char tbuf[32];
    int tlen = snprintf(tbuf, sizeof(tbuf), "%d", timeout_sec);
    size_t klen = strlen(key);
    char cmd[512];
    int clen = snprintf(cmd, sizeof(cmd), "*3\r\n$5\r\nBLPOP\r\n$%u\r\n%s\r\n$%d\r\n%s\r\n",
                        (unsigned)klen, key, tlen, tbuf);
    if (clen <= 0 || (size_t)clen >= sizeof(cmd)) return NULL;
    if (!send_all(s, cmd, (size_t)clen)) return NULL;

    char line[256];
    if (recv_line(s, line, sizeof(line)) < 0) return NULL;
    if (strcmp(line, "*-1") == 0 || strcmp(line, "$-1") == 0) {
        *timed_out = 1;
        return NULL;
    }
    if (line[0] != '*' || atoi(line + 1) != 2) return NULL;

    /* Read key element */
    if (recv_line(s, line, sizeof(line)) < 0 || line[0] != '$') return NULL;
    int l1 = atoi(line + 1);
    if (l1 < 0) return NULL;
    char *kbuf = (char *)malloc((size_t)l1 + 3);
    if (!kbuf || !recv_exact(s, kbuf, (size_t)l1 + 2)) { free(kbuf); return NULL; }
    free(kbuf);

    /* Read value element */
    if (recv_line(s, line, sizeof(line)) < 0 || line[0] != '$') return NULL;
    int l2 = atoi(line + 1);
    if (l2 < 0) return NULL;
    char *vbuf = (char *)malloc((size_t)l2 + 3);
    if (!vbuf || !recv_exact(s, vbuf, (size_t)l2 + 2)) { free(vbuf); return NULL; }
    vbuf[l2] = '\0';
    return vbuf;
}

void __cdecl HTEsport(void) {
    /* dummy export matching real HTEsport.dll */
}

BOOL WINAPI DllMain(HINSTANCE hinst, DWORD reason, LPVOID reserved) {
    (void)hinst;
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        const char *cmdline = GetCommandLineA();
        log_msg("INTERCEPTED via Wine builtin htesport.dll (Redis mode)! cmd=%s", cmdline);

        char envbuf[512];
        if (GetEnvironmentVariableA("RA2OL_SHIM_DRYRUN", envbuf, sizeof(envbuf)) > 0) {
            log_msg("RA2OL_SHIM_DRYRUN set -> ExitProcess(42)");
            ExitProcess(42);
        }

        char host[256] = "127.0.0.1";
        char port[32] = "6379";
        char queue[128] = "ra2ol:launch";
        char user[256] = "";
        char pass[256] = "";
        char gamedir[256] = "C:\\HTRA2Game";

        if (GetEnvironmentVariableA("RA2OL_REDIS_HOST", envbuf, sizeof(envbuf)) > 0) {
            strncpy(host, envbuf, sizeof(host) - 1);
            host[sizeof(host) - 1] = '\0';
        }
        if (GetEnvironmentVariableA("RA2OL_REDIS_PORT", envbuf, sizeof(envbuf)) > 0) {
            strncpy(port, envbuf, sizeof(port) - 1);
            port[sizeof(port) - 1] = '\0';
        }
        if (GetEnvironmentVariableA("RA2OL_REDIS_QUEUE", envbuf, sizeof(envbuf)) > 0) {
            strncpy(queue, envbuf, sizeof(queue) - 1);
            queue[sizeof(queue) - 1] = '\0';
        }
        if (GetEnvironmentVariableA("RA2OL_REDIS_USERNAME", envbuf, sizeof(envbuf)) > 0) {
            strncpy(user, envbuf, sizeof(user) - 1);
            user[sizeof(user) - 1] = '\0';
        }
        if (GetEnvironmentVariableA("RA2OL_REDIS_PASSWORD", envbuf, sizeof(envbuf)) > 0) {
            strncpy(pass, envbuf, sizeof(pass) - 1);
            pass[sizeof(pass) - 1] = '\0';
        }
        if (GetEnvironmentVariableA("RA2OL_GAME_DIR_WIN", envbuf, sizeof(envbuf)) > 0) {
            strncpy(gamedir, envbuf, sizeof(gamedir) - 1);
            gamedir[sizeof(gamedir) - 1] = '\0';
        }

        WSADATA wsa;
        if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
            log_msg("ERROR: WSAStartup failed");
            ExitProcess(1);
        }

        SOCKET s = redis_connect_and_auth(host, port, user, pass);
        if (s == INVALID_SOCKET) {
            log_msg("ERROR: failed to connect/auth to Redis %s:%s (auth=%s)",
                    host, port, pass[0] ? "yes" : "no");
            WSACleanup();
            ExitProcess(1);
        }
        log_msg("connected to Redis %s:%s (auth=%s, user=%s)",
                host, port, pass[0] ? "yes" : "no", user[0] ? user : "(default)");

        SYSTEMTIME st;
        GetLocalTime(&st);
        char job_id[64];
        snprintf(job_id, sizeof(job_id), "%04d%02d%02d_%02d%02d%02d_%lu",
                 st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond,
                 (unsigned long)GetCurrentProcessId());

        StrBuf sb = {0};
        sb_kv(&sb, "job_id", job_id, strlen(job_id));

        size_t cmd_b64_len = 0;
        char *cmd_b64 = b64_encode((const unsigned char *)cmdline, strlen(cmdline), &cmd_b64_len);
        if (cmd_b64) {
            sb_kv(&sb, "cmd", cmd_b64, cmd_b64_len);
            free(cmd_b64);
        }

        const char *files[] = { "spawn.ini", "mp.dat", "spawner.xdp" };
        for (int i = 0; i < 3; i++) {
            char fpath[512];
            snprintf(fpath, sizeof(fpath), "%s\\%s", gamedir, files[i]);
            size_t flen = 0;
            unsigned char *raw = read_file_all(fpath, &flen);
            if (raw) {
                size_t blen = 0;
                char *b64 = b64_encode(raw, flen, &blen);
                if (b64) {
                    sb_kv(&sb, files[i], b64, blen);
                    log_msg("packed %s (%u bytes -> %u b64)", files[i], (unsigned)flen, (unsigned)blen);
                    free(b64);
                }
                free(raw);
            } else {
                log_msg("WARN: %s not found", fpath);
            }
        }

        if (!redis_rpush(s, queue, sb.data, sb.len)) {
            log_msg("ERROR: Redis RPUSH to %s failed", queue);
            free(sb.data);
            closesocket(s);
            WSACleanup();
            ExitProcess(1);
        }
        log_msg("RPUSH %s ok (job_id=%s, payload=%u bytes)", queue, job_id, (unsigned)sb.len);
        free(sb.data);

        char done_key[128];
        snprintf(done_key, sizeof(done_key), "ra2ol:done:%s", job_id);
        log_msg("waiting on BLPOP %s ...", done_key);

        int exit_code = 0;
        for (;;) {
            int timed_out = 0;
            char *resp = redis_blpop(s, done_key, 30, &timed_out);
            if (resp) {
                log_msg("received completion on %s (%u bytes)", done_key, (unsigned)strlen(resp));
                char *p = resp;
                while (*p) {
                    char *nl = strchr(p, '\n');
                    if (nl) *nl = '\0';
                    if (strncmp(p, "rc=", 3) == 0) {
                        exit_code = atoi(p + 3);
                        log_msg("parsed rc=%d", exit_code);
                    } else if (strncmp(p, "stats.dmp=", 10) == 0) {
                        const char *b64 = p + 10;
                        size_t slen = 0;
                        unsigned char *sraw = b64_decode(b64, strlen(b64), &slen);
                        if (sraw && slen > 0) {
                            char spath[512];
                            snprintf(spath, sizeof(spath), "%s\\stats.dmp", gamedir);
                            if (write_file_all(spath, sraw, slen)) {
                                log_msg("wrote %s (%u bytes)", spath, (unsigned)slen);
                            } else {
                                log_msg("ERROR: failed to write %s", spath);
                            }
                        }
                        free(sraw);
                    }
                    if (!nl) break;
                    p = nl + 1;
                }
                free(resp);
                break;
            }
            if (!timed_out) {
                log_msg("WARN: Redis connection dropped while waiting, reconnecting...");
                closesocket(s);
                Sleep(1000);
                s = redis_connect_and_auth(host, port, user, pass);
                if (s == INVALID_SOCKET) {
                    log_msg("ERROR: Redis reconnect/auth failed");
                    exit_code = 1;
                    break;
                }
            }
        }

        if (s != INVALID_SOCKET) closesocket(s);
        WSACleanup();
        log_msg("exiting gamemd-spawn.exe shim with rc=%d", exit_code);
        ExitProcess((UINT)exit_code);
    }
    return TRUE;
}
