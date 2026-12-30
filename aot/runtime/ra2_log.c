#define _GNU_SOURCE
#include "ra2_log.h"
#include <stdlib.h>
#include <string.h>

unsigned ra2_log_mask = 0;

static int has_token(const char *list, const char *tok) {
    size_t n = strlen(tok);
    for (const char *p = list; (p = strstr(p, tok)) != NULL; p += n) {
        int start_ok = (p == list) || p[-1] == ',' || p[-1] == ' ' || p[-1] == ':';
        int end_ok = p[n] == '\0' || p[n] == ',' || p[n] == ' ' || p[n] == ':';
        if (start_ok && end_ok) return 1;
    }
    return 0;
}

void ra2_log_init(void) {
    const char *e = getenv("RA2_LOG");
    unsigned m = 0;
    if (e && *e) {
        if (has_token(e, "all")) m = 0x1FFu;
        if (has_token(e, "file")) m |= RA2_LOG_FILE;
        if (has_token(e, "video")) m |= RA2_LOG_VIDEO;
        if (has_token(e, "iat")) m |= RA2_LOG_IAT;
        if (has_token(e, "wsock")) m |= RA2_LOG_WSOCK;
        if (has_token(e, "com")) m |= RA2_LOG_COM;
        if (has_token(e, "thread") || has_token(e, "threads")) m |= RA2_LOG_THREAD;
        if (has_token(e, "stats")) m |= RA2_LOG_STATS;
        if (has_token(e, "input")) m |= RA2_LOG_INPUT;
        if (has_token(e, "diag")) m |= RA2_LOG_DIAG;
    }
    ra2_log_mask = m;
}
