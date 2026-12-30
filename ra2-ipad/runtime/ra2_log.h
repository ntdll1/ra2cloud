#ifndef RA2_LOG_H
#define RA2_LOG_H
#include <stdio.h>

/* Runtime log categories, enabled with RA2_LOG=<list>:
 *   file, video, iat, wsock, com, thread, stats, input, diag, all
 * Default (unset or empty): quiet; only errors, halts and crash diagnostics print.
 * "iat" also turns on the per-call [IAT #n] trace (same as --trace-iat).
 * "stats" prints the end-of-run per-API IAT call counters.
 * "input" traces mouse/keyboard messages delivered to the guest
 *   (Peek/GetMessage, DispatchMessage) and every 120th GetCursorPos.
 * "diag" traces match-end and menu diagnostics: stubbed resource/dialog
 *   calls, DirectSound buffer lifetime/transport, and long gaps in which
 *   the main guest thread did not let worker threads run. */
enum {
    RA2_LOG_FILE   = 1u << 0,
    RA2_LOG_VIDEO  = 1u << 1,
    RA2_LOG_IAT    = 1u << 2,
    RA2_LOG_WSOCK  = 1u << 3,
    RA2_LOG_COM    = 1u << 4,
    RA2_LOG_THREAD = 1u << 5,
    RA2_LOG_STATS  = 1u << 6,
    RA2_LOG_INPUT  = 1u << 7,
    RA2_LOG_DIAG   = 1u << 8,
};

extern unsigned ra2_log_mask;
void ra2_log_init(void);

#define RA2_LOG(cat, ...) do { if (ra2_log_mask & (cat)) fprintf(stderr, __VA_ARGS__); } while (0)

#endif
