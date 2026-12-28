#define _POSIX_C_SOURCE 200809L
#if defined(__APPLE__)
/* Expose SO_NOSIGPIPE, which is hidden under a strict POSIX feature macro. */
#define _DARWIN_C_SOURCE 1
#endif
#include "ra2_bridge_client.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

/* ---- Minimal Base64 encode / decode ---- */

static const char B64_ENC[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static char *b64_encode(const uint8_t *in, size_t len, size_t *out_len) {
    size_t olen = 4 * ((len + 2) / 3);
    char *out = (char *)malloc(olen + 1);
    if (!out) return NULL;
    size_t i = 0, j = 0;
    while (i < len) {
        uint32_t a = in[i++];
        uint32_t b = (i < len) ? in[i++] : 0;
        uint32_t c = (i < len) ? in[i++] : 0;
        uint32_t triple = (a << 16) | (b << 8) | c;
        out[j++] = B64_ENC[(triple >> 18) & 0x3F];
        out[j++] = B64_ENC[(triple >> 12) & 0x3F];
        out[j++] = B64_ENC[(triple >> 6) & 0x3F];
        out[j++] = B64_ENC[triple & 0x3F];
    }
    size_t mod = len % 3;
    if (mod == 1) {
        out[olen - 2] = '=';
        out[olen - 1] = '=';
    } else if (mod == 2) {
        out[olen - 1] = '=';
    }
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

static uint8_t *b64_decode(const char *in, size_t in_len, size_t *out_len) {
    uint8_t *out = (uint8_t *)malloc((in_len / 4) * 3 + 4);
    if (!out) return NULL;
    size_t o = 0;
    uint32_t buf = 0;
    int bits = 0;
    for (size_t i = 0; i < in_len; i++) {
        unsigned char c = (unsigned char)in[i];
        if (c == '=' || c == '\r' || c == '\n' || c == ' ' || c == '\t') continue;
        int v = b64_val(c);
        if (v < 0) {
            free(out);
            return NULL;
        }
        buf = (buf << 6) | (uint32_t)v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[o++] = (uint8_t)((buf >> bits) & 0xFF);
        }
    }
    if (out_len) *out_len = o;
    return out;
}

/* ---- Minimal HTTP/1.1 client over POSIX TCP ---- */

static int tcp_connect(const char *host, int port) {
    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%d", port);
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host, port_str, &hints, &res) != 0) return -1;

    int fd = -1;
    for (struct addrinfo *p = res; p; p = p->ai_next) {
        fd = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) continue;
#if defined(__APPLE__) && defined(SO_NOSIGPIPE)
        /* Darwin has no MSG_NOSIGNAL: suppress SIGPIPE per socket instead. */
        {
            int one = 1;
            (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        }
#endif
        if (connect(fd, p->ai_addr, p->ai_addrlen) == 0) break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

/* A peer that closes early must not kill the process with SIGPIPE. */
#if defined(MSG_NOSIGNAL)
#define RA2_SEND_FLAGS MSG_NOSIGNAL
#else
#define RA2_SEND_FLAGS 0
#endif

static int send_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, RA2_SEND_FLAGS);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        sent += (size_t)n;
    }
    return 0;
}

static int http_request(
    const ra2_bridge_cfg_t *cfg,
    const char *method,
    const char *path,
    const char *body,
    size_t body_len,
    int *out_status,
    char **out_body,
    size_t *out_body_len) {

    int fd = tcp_connect(cfg->host, cfg->port);
    if (fd < 0) return -1;

    char hdr[1024];
    int hlen;
    if (cfg->token[0]) {
        hlen = snprintf(hdr, sizeof(hdr),
            "%s %s HTTP/1.1\r\n"
            "Host: %s:%d\r\n"
            "Authorization: Bearer %s\r\n"
            "Accept-Encoding: identity\r\n"
            "Content-Type: application/json\r\n"
            "Content-Length: %zu\r\n"
            "Connection: close\r\n\r\n",
            method, path, cfg->host, cfg->port, cfg->token, body_len);
    } else {
        hlen = snprintf(hdr, sizeof(hdr),
            "%s %s HTTP/1.1\r\n"
            "Host: %s:%d\r\n"
            "Accept-Encoding: identity\r\n"
            "Content-Type: application/json\r\n"
            "Content-Length: %zu\r\n"
            "Connection: close\r\n\r\n",
            method, path, cfg->host, cfg->port, body_len);
    }
    if (hlen <= 0 || (size_t)hlen >= sizeof(hdr)) {
        close(fd);
        return -1;
    }
    if (send_all(fd, hdr, (size_t)hlen) != 0) {
        close(fd);
        return -1;
    }
    if (body && body_len > 0 && send_all(fd, body, body_len) != 0) {
        close(fd);
        return -1;
    }

    size_t cap = 65536, len = 0;
    char *resp = (char *)malloc(cap);
    if (!resp) {
        close(fd);
        return -1;
    }
    for (;;) {
        if (len + 16384 > cap) {
            cap *= 2;
            char *tmp = (char *)realloc(resp, cap);
            if (!tmp) {
                free(resp);
                close(fd);
                return -1;
            }
            resp = tmp;
        }
        ssize_t n = recv(fd, resp + len, cap - len - 1, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            free(resp);
            close(fd);
            return -1;
        }
        if (n == 0) break;
        len += (size_t)n;
    }
    close(fd);
    resp[len] = '\0';

    int status = 0;
    if (sscanf(resp, "HTTP/%*d.%*d %d", &status) != 1) {
        free(resp);
        return -1;
    }
    char *sep = strstr(resp, "\r\n\r\n");
    if (!sep) {
        free(resp);
        return -1;
    }
    char *bstart = sep + 4;
    size_t blen = len - (size_t)(bstart - resp);
    char *bcopy = (char *)malloc(blen + 1);
    if (!bcopy) {
        free(resp);
        return -1;
    }
    memcpy(bcopy, bstart, blen);
    bcopy[blen] = '\0';
    free(resp);

    *out_status = status;
    *out_body = bcopy;
    *out_body_len = blen;
    return 0;
}

/* ---- Minimal flat JSON string extractor for known bridge keys ---- */

static int json_extract_string(
    const char *json,
    const char *key,
    const char **val_start,
    size_t *val_len) {

    char pat[128];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return -1;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    if (*p != ':') return -1;
    p++;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    if (*p != '"') return -1;
    p++;
    const char *start = p;
    while (*p && *p != '"') {
        if (*p == '\\' && p[1]) p += 2;
        else p++;
    }
    if (*p != '"') return -1;
    *val_start = start;
    *val_len = (size_t)(p - start);
    return 0;
}

static int write_file_bytes(const char *dir, const char *name, const uint8_t *data, size_t len) {
    /* Reject path traversal */
    if (strchr(name, '/') || strchr(name, '\\') || strstr(name, "..")) return -1;
    char path[1024];
    int n = snprintf(path, sizeof(path), "%s/%s", dir, name);
    if (n <= 0 || (size_t)n >= sizeof(path)) return -1;
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    size_t w = (len > 0) ? fwrite(data, 1, len, f) : 0;
    fclose(f);
    return (w == len) ? 0 : -1;
}

int ra2_bridge_poll_launch(
    const ra2_bridge_cfg_t *cfg,
    int timeout_sec,
    const char *game_dir,
    ra2_launch_job_t *out_job) {

    if (!cfg || !game_dir || !out_job) return -1;
    memset(out_job, 0, sizeof(*out_job));

    char path[128];
    snprintf(path, sizeof(path), "/api/launch?timeout=%d", timeout_sec > 0 ? timeout_sec : 25);

    int status = 0;
    char *body = NULL;
    size_t body_len = 0;
    if (http_request(cfg, "GET", path, NULL, 0, &status, &body, &body_len) != 0) {
        return -1;
    }
    if (status == 204) {
        free(body);
        return 0;
    }
    if (status != 200) {
        free(body);
        return -1;
    }

    const char *s = NULL;
    size_t slen = 0;
    if (json_extract_string(body, "job_id", &s, &slen) != 0 || slen >= sizeof(out_job->job_id)) {
        free(body);
        return -1;
    }
    memcpy(out_job->job_id, s, slen);
    out_job->job_id[slen] = '\0';

    if (json_extract_string(body, "cmd", &s, &slen) == 0 && slen < sizeof(out_job->cmd)) {
        memcpy(out_job->cmd, s, slen);
        out_job->cmd[slen] = '\0';
    }

    const char *known_files[] = {"spawn.ini", "mp.dat", "spawner.xdp"};
    int written = 0;
    for (size_t i = 0; i < sizeof(known_files) / sizeof(known_files[0]); i++) {
        if (json_extract_string(body, known_files[i], &s, &slen) == 0) {
            size_t dlen = 0;
            uint8_t *dec = b64_decode(s, slen, &dlen);
            if (!dec) {
                free(body);
                return -1;
            }
            int rc = write_file_bytes(game_dir, known_files[i], dec, dlen);
            free(dec);
            if (rc != 0) {
                free(body);
                return -1;
            }
            written++;
        }
    }
    free(body);
    out_job->files_written = written;
    return (written > 0) ? 1 : -1;
}

int ra2_bridge_post_done(
    const ra2_bridge_cfg_t *cfg,
    const char *job_id,
    int exit_code,
    const char *game_dir) {

    if (!cfg || !job_id || !job_id[0] || !game_dir) return -1;

    char *stats_b64 = NULL;
    size_t stats_b64_len = 0;
    int have_stats = 0;

    char stats_path[1024];
    snprintf(stats_path, sizeof(stats_path), "%s/stats.dmp", game_dir);
    FILE *f = fopen(stats_path, "rb");
    if (f) {
        fseek(f, 0, SEEK_END);
        long sz = ftell(f);
        fseek(f, 0, SEEK_SET);
        if (sz > 0 && sz < 16 * 1024 * 1024) {
            uint8_t *raw = (uint8_t *)malloc((size_t)sz);
            if (raw) {
                if (fread(raw, 1, (size_t)sz, f) == (size_t)sz) {
                    stats_b64 = b64_encode(raw, (size_t)sz, &stats_b64_len);
                    have_stats = (stats_b64 != NULL && stats_b64_len > 0);
                }
                free(raw);
            }
        }
        fclose(f);
    }

    size_t json_cap = stats_b64_len + 128;
    char *json_body = (char *)malloc(json_cap);
    if (!json_body) {
        free(stats_b64);
        return -1;
    }
    /* Field name follows docs/ARCHITECTURE.md and docker/http_bridge.py. */
    int jlen = snprintf(json_body, json_cap,
        "{\"rc\":%d,\"stats_dmp\":\"%s\"}",
        exit_code, stats_b64 ? stats_b64 : "");
    free(stats_b64);

    char path[256];
    snprintf(path, sizeof(path), "/api/done/%s", job_id);

    int status = 0;
    char *resp = NULL;
    size_t resp_len = 0;
    int rc = http_request(cfg, "POST", path, json_body, (size_t)jlen, &status, &resp, &resp_len);
    free(json_body);
    free(resp);
    if (rc != 0 || status != 200) return RA2_BRIDGE_ERR;
    return have_stats ? RA2_BRIDGE_OK : RA2_BRIDGE_NO_STATS;
}
