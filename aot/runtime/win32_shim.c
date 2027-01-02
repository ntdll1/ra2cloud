#define _GNU_SOURCE
#include "ra2_log.h"
#include "win32_shim.h"
#include "win32_dialog.h"
#include "mem.h"
#include "iat_table.h"
#include "com_hle.h"
#include "guest_threads.h"
#include "ra2_fs.h"
#include "ra2_aot_internal.h"
#include "ra2_hal.h"
#include "ra2_hal_input.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/ioctl.h>
#include <netinet/in.h>
#include <netdb.h>
#include <poll.h>
#include <strings.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <dirent.h>
#include <fnmatch.h>
#include "ra2_darwin_compat.h"
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>

/* RA2_LOG=input: mouse (0x0200..0x020E) and keyboard (0x0100..0x0109) messages only. */
static inline int input_msg_is_traced(uint32_t msg) {
    return (msg >= 0x0200u && msg <= 0x020Eu) || (msg >= 0x0100u && msg <= 0x0109u);
}
#define INPUT_TRACE(api, m_, wp_, lp_, x_, y_) do { \
    if ((ra2_log_mask & RA2_LOG_INPUT) && input_msg_is_traced(m_)) \
        fprintf(stderr, "[input] %s msg=0x%04x wp=0x%08x lp=0x%08x pt=(%d,%d)\n", \
                (api), (unsigned)(m_), (unsigned)(wp_), (unsigned)(lp_), (int)(x_), (int)(y_)); \
} while (0)

int ra2_trace_iat = 0;
static ra2_ui_poll_fn g_ui_poll_cb = NULL;

void win32_set_ui_poll_callback(ra2_ui_poll_fn fn) {
    g_ui_poll_cb = fn;
}

/* ==================== In-Process COM Class Factory Registry ==================== */
#define MAX_COM_CLASSES 256
typedef struct {
    int      used;
    uint8_t  clsid[16];
    uint32_t factory_va;
} com_class_reg_t;
static com_class_reg_t g_com_classes[MAX_COM_CLASSES];
static uint32_t g_com_reg_count = 0;

static int parse_guid_utf16(const uint8_t *wstr, uint8_t out[16]) {
    /* Parse "{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}" (UTF-16LE) into Win32 GUID bytes */
    char ascii[64];
    int n = 0;
    for (int i = 0; i < 63; i++) {
        uint16_t ch = (uint16_t)wstr[i * 2] | ((uint16_t)wstr[i * 2 + 1] << 8);
        if (ch == 0) break;
        ascii[n++] = (char)(ch & 0x7Fu);
    }
    ascii[n] = '\0';
    unsigned int d1 = 0, d2 = 0, d3 = 0;
    unsigned int b[8] = {0};
    const char *p = (ascii[0] == '{') ? ascii + 1 : ascii;
    if (sscanf(p, "%8x-%4x-%4x-%2x%2x-%2x%2x%2x%2x%2x%2x",
               &d1, &d2, &d3, &b[0], &b[1], &b[2], &b[3], &b[4], &b[5], &b[6], &b[7]) != 11) {
        return -1;
    }
    out[0] = (uint8_t)(d1);       out[1] = (uint8_t)(d1 >> 8);
    out[2] = (uint8_t)(d1 >> 16); out[3] = (uint8_t)(d1 >> 24);
    out[4] = (uint8_t)(d2);       out[5] = (uint8_t)(d2 >> 8);
    out[6] = (uint8_t)(d3);       out[7] = (uint8_t)(d3 >> 8);
    for (int i = 0; i < 8; i++) out[8 + i] = (uint8_t)b[i];
    return 0;
}

/* ==================== Winsock 1.1 / WSOCK32 POSIX UDP Shim ==================== */
#define MAX_WSOCKS 64
#define WSOCK_HANDLE_BASE 0x00050000u
#define WIN_INVALID_SOCKET 0xFFFFFFFFu
#define WIN_SOCKET_ERROR   0xFFFFFFFFu

typedef struct {
    int      used;
    int      fd;
    int      nonblock;
    uint32_t async_hwnd;
    uint32_t async_msg;
    uint32_t async_events;
    uint8_t  read_armed;   /* FD_READ may be posted (cleared on post, set on recv/recvfrom) */
    uint8_t  write_armed;  /* FD_WRITE may be posted (cleared on post, set on WSAEWOULDBLOCK send) */
} wsock_slot_t;

static wsock_slot_t g_wsocks[MAX_WSOCKS];
static uint32_t g_wsa_last_error = 0;
static uint32_t g_wsock_scratch_va = 0x7D018000u; /* inet_ntoa + hostent scratch */
static uint64_t g_wsock_sendto_cnt = 0, g_wsock_recvfrom_cnt = 0;

static uint32_t errno_to_wsa(int e) {
    switch (e) {
        case 0: return 0;
        case EAGAIN:
#if EWOULDBLOCK != EAGAIN
        case EWOULDBLOCK:
#endif
            return 10035u; /* WSAEWOULDBLOCK */
        case EINPROGRESS: return 10036u;
        case EALREADY:    return 10037u;
        case EBADF:
        case ENOTSOCK:    return 10038u;
        case EMSGSIZE:    return 10040u;
        case EAFNOSUPPORT:return 10047u;
        case EADDRINUSE:  return 10048u;
        case EADDRNOTAVAIL:return 10049u;
        case ENETUNREACH: return 10051u;
        case ECONNRESET:  return 10054u;
        case ENOBUFS:     return 10055u;
        case ENOTCONN:    return 10057u;
        case ETIMEDOUT:   return 10060u;
        case ECONNREFUSED:return 10061u;
        case EINVAL:      return 10022u;
        case EACCES:      return 10013u;
        default:          return 10022u;
    }
}

static wsock_slot_t *wsock_get(uint32_t h) {
    if (h < WSOCK_HANDLE_BASE) return NULL;
    uint32_t idx = h - WSOCK_HANDLE_BASE;
    if (idx >= MAX_WSOCKS || !g_wsocks[idx].used) return NULL;
    return &g_wsocks[idx];
}

static void wsock_read_sockaddr(CPU *c, uint32_t va, struct sockaddr_in *sa) {
    memset(sa, 0, sizeof(*sa));
    sa->sin_family = AF_INET;
    sa->sin_port = mem_r16(c, va + 2u);
    uint32_t ip_net = mem_r32(c, va + 4u);
    memcpy(&sa->sin_addr.s_addr, &ip_net, 4);
}

static void wsock_write_sockaddr(CPU *c, uint32_t va, const struct sockaddr_in *sa) {
    mem_w16(c, va + 0u, 2u /* AF_INET */);
    mem_w16(c, va + 2u, sa->sin_port);
    uint32_t ip_net = 0;
    memcpy(&ip_net, &sa->sin_addr.s_addr, 4);
    mem_w32(c, va + 4u, ip_net);
    mem_w32(c, va + 8u, 0u);
    mem_w32(c, va + 12u, 0u);
}

/* Posted-message queue (PostMessageA + WSAAsyncSelect notifications), FIFO. */
#define MAX_POSTED_MSGS 256
typedef struct { uint32_t hwnd, msg, wp, lp; } posted_msg_t;
static posted_msg_t g_posted[MAX_POSTED_MSGS];
static uint32_t g_posted_head = 0, g_posted_count = 0;

static int posted_push(uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (g_posted_count >= MAX_POSTED_MSGS) return 0;
    g_posted[(g_posted_head + g_posted_count) % MAX_POSTED_MSGS] = (posted_msg_t){ hwnd, msg, wp, lp };
    g_posted_count++;
    return 1;
}

static int posted_msg_matches(uint32_t hwnd, uint32_t m, uint32_t fmin, uint32_t fmax) {
    (void)hwnd;
    return (fmin == 0u && fmax == 0u) || (m >= fmin && m <= fmax);
}

/* Fetch the first queued posted message matching the filter; remove it if requested. */
static int posted_fetch(uint32_t hwnd_filter, uint32_t fmin, uint32_t fmax, int remove, posted_msg_t *out) {
    for (uint32_t i = 0; i < g_posted_count; i++) {
        uint32_t idx = (g_posted_head + i) % MAX_POSTED_MSGS;
        posted_msg_t *m = &g_posted[idx];
        if (hwnd_filter && m->hwnd != hwnd_filter) continue;
        if (!posted_msg_matches(m->hwnd, m->msg, fmin, fmax)) continue;
        *out = *m;
        if (remove) {
            for (uint32_t j = i; j + 1u < g_posted_count; j++) {
                g_posted[(g_posted_head + j) % MAX_POSTED_MSGS] =
                    g_posted[(g_posted_head + j + 1u) % MAX_POSTED_MSGS];
            }
            g_posted_count--;
        }
        return 1;
    }
    return 0;
}

#define WSOCK_FD_READ  0x01u
#define WSOCK_FD_WRITE 0x02u

/* Poll WSAAsyncSelect sockets (timeout 0) and queue pending FD_READ / FD_WRITE notifications.
 * Windows semantics: FD_READ is posted once and re-armed by recv/recvfrom; FD_WRITE is posted
 * once when async select is enabled and re-armed when send/sendto fails with WSAEWOULDBLOCK. */
static void wsock_collect_async_events(void) {
    for (int i = 0; i < MAX_WSOCKS; i++) {
        wsock_slot_t *s = &g_wsocks[i];
        if (!s->used || s->async_msg == 0 || s->async_events == 0) continue;
        int want_read  = (s->async_events & WSOCK_FD_READ) && s->read_armed;
        int want_write = (s->async_events & WSOCK_FD_WRITE) && s->write_armed;
        if (!want_read && !want_write) continue;
        struct pollfd pfd;
        pfd.fd = s->fd;
        pfd.events = (short)((want_read ? POLLIN : 0) | (want_write ? POLLOUT : 0));
        pfd.revents = 0;
        int rc = poll(&pfd, 1, 0);
        if (rc <= 0) continue;
        uint32_t h = WSOCK_HANDLE_BASE + (uint32_t)i;
        uint32_t hwnd = s->async_hwnd ? s->async_hwnd : 0x00060001u;
        if (want_read && (pfd.revents & (POLLIN | POLLERR | POLLHUP))) {
            if (posted_push(hwnd, s->async_msg, h, WSOCK_FD_READ)) {
                s->read_armed = 0;
                RA2_LOG(RA2_LOG_WSOCK, "[WSOCK] post FD_READ h=0x%x msg=0x%x\n", h, s->async_msg);
            }
        }
        if (want_write && (pfd.revents & POLLOUT)) {
            if (posted_push(hwnd, s->async_msg, h, WSOCK_FD_WRITE)) {
                s->write_armed = 0;
                RA2_LOG(RA2_LOG_WSOCK, "[WSOCK] post FD_WRITE h=0x%x msg=0x%x\n", h, s->async_msg);
            }
        }
    }
}


/* Guest memory layout for runtime allocations:
 *  0x20000000 .. 0x4FFFFFFF : Heap allocator (768 MB)
 *  0x50000000 .. 0x6FFFFFFF : VirtualAlloc allocator (512 MB)
 *  0x7D000000 .. 0x7D0FFFFF : Static runtime strings (cmdline, env, etc.)
 *  0x7E000000 .. 0x7E00FFFF : GetProcAddress synthetic stubs
 *  0x7F000000 .. 0x7F00FFFF : IAT synthetic stubs
 */
static uint32_t g_heap_ptr = 0x20001000u;
static uint32_t g_valloc_ptr = 0x50000000u;
static uint32_t g_static_ptr = 0x7D000000u;

static uint32_t g_cmdline_a_va = 0;
static uint32_t g_cmdline_w_va = 0;
static uint32_t g_env_a_va = 0;
static uint32_t g_env_w_va = 0;
static char g_exe_path[260] = "C:\\HTRA2Game\\gamemd-spawn.exe";
#define g_last_error (*ra2_thread_last_error())
static uint32_t g_wndproc_va = 0;

static uint32_t call_guest_wndproc(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (!g_wndproc_va) return 0;
    uint32_t saved_eip = c->eip;
    /* stdcall: push lp, wp, msg, hwnd, fake_ret */
    push32(c, lp);
    push32(c, wp);
    push32(c, msg);
    push32(c, hwnd);
    push32(c, 0xDEADBEEFu);
    ra2_dispatch_call(c, g_wndproc_va);
    c->eip = saved_eip;
    return c->eax;
}

/* TLS / FLS slots */
#define MAX_TLS 128
#define g_tls_vals_note 1
static uint8_t  g_tls_used[MAX_TLS];

/* File handle table: Win32 HANDLE = 0x00010000 + idx */
#define MAX_FILES 512
typedef struct {
    int used;
    int fd;
    char path[512];
} guest_file_t;
static guest_file_t g_files[MAX_FILES];

/* FindFirstFile handle table: HANDLE = 0x00020000 + idx */
#define MAX_FINDS 64
typedef struct {
    int used;
    DIR *dir;
    DIR *dir2;          /* overlay: game_dir listing after user_dir listing */
    char dir_path[512];
    char dir2_path[512];
    char pattern[256];
} guest_find_t;

static int find_next_match(guest_find_t *gf, char *out_name, size_t out_sz);
static int find_next_match_dir2(guest_find_t *gf, char *out_name, size_t out_sz);

/* Next match across the primary dir and, for the overlay, the game_dir listing
 * (entries already present in the primary dir are skipped there). */
static int find_next_any(guest_find_t *gf, char *out_name, size_t out_sz) {
    if (gf->dir && find_next_match(gf, out_name, out_sz)) return 1;
    if (!gf->dir2) return 0;
    while (find_next_match_dir2(gf, out_name, out_sz)) {
        char probe[1200];
        struct stat st;
        snprintf(probe, sizeof(probe), "%s/%s", gf->dir_path, out_name);
        if (stat(probe, &st) == 0) continue; /* shadowed by user_dir */
        return 1;
    }
    return 0;
}

static void find_close_dirs(guest_find_t *gf) {
    if (gf->dir) closedir(gf->dir);
    if (gf->dir2) closedir(gf->dir2);
    gf->dir = NULL;
    gf->dir2 = NULL;
}
static guest_find_t g_finds[MAX_FINDS];

/* Dynamic GetProcAddress stubs */
#define MAX_PROCS 256
typedef struct {
    char dll[64];
    char sym[128];
} proc_stub_t;
static proc_stub_t g_procs[MAX_PROCS];
static uint32_t g_proc_count = 0;

/* Per-API telemetry */
#define MAX_API_STATS 512
typedef struct {
    const char *dll;
    const char *sym;
    uint64_t count;
} api_stat_t;
static api_stat_t g_api_stats[MAX_API_STATS];
static size_t g_api_stat_count = 0;

static void record_api(const char *dll, const char *sym) {
    for (size_t i = 0; i < g_api_stat_count; i++) {
        if (strcmp(g_api_stats[i].sym, sym) == 0 && strcasecmp(g_api_stats[i].dll, dll) == 0) {
            g_api_stats[i].count++;
            return;
        }
    }
    if (g_api_stat_count < MAX_API_STATS) {
        g_api_stats[g_api_stat_count].dll = dll;
        g_api_stats[g_api_stat_count].sym = sym;
        g_api_stats[g_api_stat_count].count = 1;
        g_api_stat_count++;
    }
}

void win32_print_stats(void) {
    if (!(ra2_log_mask & (RA2_LOG_STATS | RA2_LOG_IAT))) return;
    fprintf(stderr, "=== Win32 IAT Calls (%zu unique symbols) ===\n", g_api_stat_count);
    for (size_t i = 0; i < g_api_stat_count; i++) {
        fprintf(stderr, "  %6llu  %s!%s\n",
                (unsigned long long)g_api_stats[i].count,
                g_api_stats[i].dll, g_api_stats[i].sym);
    }
}

/* Helper: allocate static string in guest memory */
static uint32_t alloc_static_a(CPU *c, const char *s, size_t extra_nuls) {
    size_t len = strlen(s) + 1 + extra_nuls;
    uint32_t va = g_static_ptr;
    memcpy(c->mem + va, s, strlen(s));
    memset(c->mem + va + strlen(s), 0, 1 + extra_nuls);
    g_static_ptr = (va + (uint32_t)len + 15u) & ~15u;
    return va;
}

static uint32_t alloc_static_w(CPU *c, const char *s, size_t extra_nuls) {
    size_t len = strlen(s);
    uint32_t va = g_static_ptr;
    for (size_t i = 0; i < len; i++) {
        mem_w16(c, va + (uint32_t)(i * 2), (uint16_t)(uint8_t)s[i]);
    }
    for (size_t i = 0; i <= extra_nuls; i++) {
        mem_w16(c, va + (uint32_t)((len + i) * 2), 0);
    }
    g_static_ptr = (va + (uint32_t)((len + 1 + extra_nuls) * 2) + 15u) & ~15u;
    return va;
}

/* Win32 cursor display counter; 0 is the default with a mouse present. */
static int g_show_cursor_count = 0;

/* ---- Cursor display state for the host (display only) -------------------
 * LoadCursorA hands out one handle per distinct cursor resource so the host
 * can tell IDC_ARROW from IDC_WAIT etc. SetCursor records the current handle.
 * Apart from the SetCursor return value (previous handle, as on Win32),
 * nothing here changes guest-visible messages or state. */
#include <pthread.h>
#include "ra2_aot.h"

#define RA2_CURSOR_HANDLE_ARROW 0x00050002u /* legacy LoadCursorA return value */
#define RA2_CURSOR_MAX_LOADED   32u
#define RA2_IDC_ARROW_ID        32512u
#define RA2_CURSOR_NAMED_BIT    0x80000000u

typedef struct {
    uint32_t handle;
    uint32_t idc;     /* integer resource id (IDC_*), or hashed name | NAMED_BIT */
} cursor_loaded_t;

static pthread_mutex_t g_cursor_lock = PTHREAD_MUTEX_INITIALIZER;
static cursor_loaded_t g_cursor_loaded[RA2_CURSOR_MAX_LOADED];
static uint32_t        g_cursor_loaded_count = 0u;
static uint32_t        g_cursor_next_handle = RA2_CURSOR_HANDLE_ARROW + 1u;
static uint32_t        g_current_cursor = 0u;
static ra2_aot_pointer_device_fn g_pointer_device_hook = NULL;

static int             g_synth_cursor_msgs = -1; /* -1 = read env on first use */
static int             g_synth_cursor_depth = 0;

/* Caller holds g_cursor_lock. */
static uint32_t cursor_handle_idc_locked(uint32_t handle) {
    for (uint32_t i = 0; i < g_cursor_loaded_count; ++i) {
        if (g_cursor_loaded[i].handle == handle) return g_cursor_loaded[i].idc;
    }
    return 0u;
}

/* Caller holds g_cursor_lock. Returns the handle for key, allocating one. */
static uint32_t cursor_load_locked(uint32_t key) {
    for (uint32_t i = 0; i < g_cursor_loaded_count; ++i) {
        if (g_cursor_loaded[i].idc == key) return g_cursor_loaded[i].handle;
    }
    uint32_t h = (key == RA2_IDC_ARROW_ID) ? RA2_CURSOR_HANDLE_ARROW : g_cursor_next_handle++;
    if (g_cursor_loaded_count < RA2_CURSOR_MAX_LOADED) {
        g_cursor_loaded[g_cursor_loaded_count].handle = h;
        g_cursor_loaded[g_cursor_loaded_count].idc = key;
        g_cursor_loaded_count++;
    }
    return h;
}

static uint32_t cursor_name_key(const char *name) {
    uint32_t hash = 2166136261u;
    for (const unsigned char *p = (const unsigned char *)name; *p; ++p) {
        hash ^= *p;
        hash *= 16777619u;
    }
    return hash | RA2_CURSOR_NAMED_BIT;
}

void ra2_aot_set_pointer_device_hook(ra2_aot_pointer_device_fn fn) {
    pthread_mutex_lock(&g_cursor_lock);
    g_pointer_device_hook = fn;
    pthread_mutex_unlock(&g_cursor_lock);
}

bool win32_pointer_device_is_mouse(void) {
    pthread_mutex_lock(&g_cursor_lock);
    ra2_aot_pointer_device_fn hook = g_pointer_device_hook;
    pthread_mutex_unlock(&g_cursor_lock);
    if (hook) return hook() != 0;
    return ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE;
}

void ra2_cursor_get_state(ra2_cursor_state_t *out) {
    if (!out) return;
    uint32_t size = out->struct_size;
    pthread_mutex_lock(&g_cursor_lock);
    uint32_t handle = g_current_cursor;
    int32_t count = g_show_cursor_count;
    uint32_t idc = cursor_handle_idc_locked(handle);
    pthread_mutex_unlock(&g_cursor_lock);
    int32_t x = 0, y = 0;
    ra2_input_get_cursor_pos(&x, &y);
    int mouse = win32_pointer_device_is_mouse() ? 1 : 0;
    if (idc & RA2_CURSOR_NAMED_BIT) idc = 0u; /* named resource: not a standard IDC_* */
    memset(out, 0, sizeof(*out));
    out->struct_size = size ? size : (uint32_t)sizeof(*out);
    out->handle = handle;
    out->show_count = count;
    out->idc = idc;
    out->x = x;
    out->y = y;
    out->win32_visible = (count >= 0 && handle != 0u) ? 1u : 0u;
    out->visible = (out->win32_visible && mouse) ? 1u : 0u;
}

static bool hal_cursor_state_provider(ra2_cursor_display_state_t *out) {
    if (!out) return false;
    ra2_cursor_state_t s;
    memset(&s, 0, sizeof(s));
    s.struct_size = (uint32_t)sizeof(s);
    ra2_cursor_get_state(&s);
    out->idc = s.idc;
    out->game_x = s.x;
    out->game_y = s.y;
    out->show_count = s.show_count;
    out->win32_visible = s.win32_visible != 0u;
    return true;
}

bool win32_cursor_synth_enabled(void) {
    if (g_synth_cursor_msgs < 0) {
        const char *e = getenv("RA2_SYNTH_SETCURSOR");
        g_synth_cursor_msgs = (e && (strcmp(e, "0") == 0 || strcmp(e, "off") == 0)) ? 0 : 1;
    }
    return g_synth_cursor_msgs != 0;
}

void ra2_cursor_set_synth_messages(int enabled) {
    g_synth_cursor_msgs = enabled ? 1 : 0;
}

/* Re-entrancy guard: a WM_SETCURSOR/WM_NCHITTEST handler may itself dispatch. */
bool win32_cursor_synth_enter(void) {
    if (g_synth_cursor_depth > 0) return false;
    g_synth_cursor_depth++;
    return true;
}

void win32_cursor_synth_leave(void) {
    if (g_synth_cursor_depth > 0) g_synth_cursor_depth--;
}

uint32_t win32_call_main_wndproc_msg(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) {
    return call_guest_wndproc(c, hwnd, msg, wp, lp);
}

static bool     g_last_mm_valid = false;
static uint32_t g_last_mm_wp    = 0u;
static uint32_t g_last_mm_lp    = 0u;
static int32_t  g_last_mm_x     = 0;
static int32_t  g_last_mm_y     = 0;
static uint32_t g_non_synth_removals = 0u;
#define RA2_SYNTH_FAIR_STREAK 8u

void win32_init(CPU *c, const char *cmdline, const char *exe_path) {
    g_show_cursor_count = 0;
    pthread_mutex_lock(&g_cursor_lock);
    /* Windows starts with the arrow cursor selected. */
    g_current_cursor = cursor_load_locked(RA2_IDC_ARROW_ID);
    pthread_mutex_unlock(&g_cursor_lock);
    g_synth_cursor_depth = 0;
    g_last_mm_valid = false;
    g_non_synth_removals = 0u;
    g_heap_ptr = 0x20001000u;
    g_valloc_ptr = 0x50000000u;
    g_static_ptr = 0x7D000000u;
    g_wsock_scratch_va = 0x7D018000u;
    g_cmdline_a_va = 0;
    g_cmdline_w_va = 0;
    g_env_a_va = 0;
    g_env_w_va = 0;
    g_wndproc_va = 0;
    win32_dialog_reset();

    memset(g_com_classes, 0, sizeof(g_com_classes));
    g_com_reg_count = 0;
    memset(g_wsocks, 0, sizeof(g_wsocks));
    g_wsa_last_error = 0;
    g_wsock_sendto_cnt = 0;
    g_wsock_recvfrom_cnt = 0;
    memset(g_posted, 0, sizeof(g_posted));
    g_posted_head = 0;
    g_posted_count = 0;
    memset(g_tls_used, 0, sizeof(g_tls_used));
    memset(g_files, 0, sizeof(g_files));
    memset(g_finds, 0, sizeof(g_finds));
    memset(g_procs, 0, sizeof(g_procs));
    g_proc_count = 0;
    memset(g_api_stats, 0, sizeof(g_api_stats));
    g_api_stat_count = 0;

    strncpy(g_exe_path, exe_path, sizeof(g_exe_path) - 1);
    g_exe_path[sizeof(g_exe_path) - 1] = '\0';
    g_cmdline_a_va = alloc_static_a(c, cmdline, 1);
    g_cmdline_w_va = alloc_static_w(c, cmdline, 1);
    g_env_a_va = alloc_static_a(c, "PATH=C:\\HTRA2Game", 2);
    g_env_w_va = alloc_static_w(c, "PATH=C:\\HTRA2Game", 2);
    ra2_threads_init(c);
    ra2_input_set_cursor_state_provider(hal_cursor_state_provider);
}

/* Heap allocator with 16-byte header { size, magic } */
#define HEAP_MAGIC 0x52413248u
static uint32_t guest_heap_alloc(CPU *c, uint32_t size, int zero);
uint32_t win32_guest_alloc(CPU *c, uint32_t size, int zero) {
    return guest_heap_alloc(c, size, zero);
}

static uint32_t guest_heap_alloc(CPU *c, uint32_t size, int zero) {
    if (size == 0) size = 1;
    uint32_t aligned = (size + 15u) & ~15u;
    if (g_heap_ptr + 16u + aligned >= 0x50000000u) return 0;
    uint32_t hdr = g_heap_ptr;
    uint32_t ptr = hdr + 16u;
    g_heap_ptr = ptr + aligned;
    mem_w32(c, hdr, size);
    mem_w32(c, hdr + 4u, HEAP_MAGIC);
    if (zero) memset(c->mem + ptr, 0, size);
    return ptr;
}

static uint32_t guest_heap_size(CPU *c, uint32_t ptr) {
    if (ptr < 0x20001010u || ptr >= 0x50000000u) return (uint32_t)-1;
    if (mem_r32(c, ptr - 12u) != HEAP_MAGIC) return (uint32_t)-1;
    return mem_r32(c, ptr - 16u);
}

static uint32_t guest_heap_realloc(CPU *c, uint32_t ptr, uint32_t new_size, int zero) {
    if (ptr == 0) return guest_heap_alloc(c, new_size, zero);
    uint32_t old_size = guest_heap_size(c, ptr);
    if (old_size == (uint32_t)-1) old_size = 0;
    uint32_t nptr = guest_heap_alloc(c, new_size, zero);
    if (!nptr) return 0;
    uint32_t copy_len = (old_size < new_size) ? old_size : new_size;
    if (copy_len > 0) memcpy(c->mem + nptr, c->mem + ptr, copy_len);
    return nptr;
}

/* Windows path -> host path resolver (read overlay: user_dir first, then game_dir). */
static void normalize_win_path(const char *win_path, char *out, size_t out_sz) {
    ra2_fs_resolve_read(win_path, out, out_sz);
}

/* Split a guest wildcard path into directory + pattern, resolve the directory
 * through the overlay (primary = user_dir copy if present, alt = game_dir copy). */
static void resolve_find_dir(const char *wpat, char *dir_primary, size_t psz,
                             char *dir_alt, size_t asz, char *base_pat, size_t bsz) {
    char rel[1024];
    ra2_fs_guest_rel(wpat, rel, sizeof(rel));
    char dir_rel[1024] = ".";
    const char *base = rel;
    char *slash = strrchr(rel, '/');
    if (slash) {
        size_t dlen = (size_t)(slash - rel);
        if (dlen == 0) dlen = 1; /* root */
        memcpy(dir_rel, rel, dlen);
        dir_rel[dlen] = 0;
        base = slash + 1;
    }
    snprintf(base_pat, bsz, "%s", base);
    ra2_fs_resolve_dir(dir_rel, dir_primary, psz, dir_alt, asz);
}

/* stdcall return helpers */
static inline uint32_t arg(const CPU *c, uint32_t n) {
    return mem_r32(c, c->esp + 4u * n); /* arg(1) = [esp+4], arg(2) = [esp+8], ... */
}

static inline void stdcall_ret(CPU *c, uint32_t nargs, uint32_t ret_val) {
    c->eax = ret_val;
    c->eip = mem_r32(c, c->esp);
    c->esp += 4u + 4u * nargs;
}

static inline void cdecl_ret(CPU *c, uint32_t ret_val) {
    c->eax = ret_val;
    c->eip = mem_r32(c, c->esp);
    c->esp += 4u;
}

static void fill_find_data(CPU *c, uint32_t out_va, const char *dir_path, const char *name) {
    memset(c->mem + out_va, 0, 320); /* sizeof(WIN32_FIND_DATAA) = 320 */
    char full[768];
    snprintf(full, sizeof(full), "%s/%s", dir_path, name);
    struct stat st;
    uint32_t attr = 0x80u; /* FILE_ATTRIBUTE_NORMAL */
    uint64_t fsz = 0;
    if (stat(full, &st) == 0) {
        if (S_ISDIR(st.st_mode)) attr = 0x10u; /* FILE_ATTRIBUTE_DIRECTORY */
        fsz = (uint64_t)st.st_size;
    }
    mem_w32(c, out_va + 0u, attr);
    mem_w32(c, out_va + 28u, (uint32_t)(fsz >> 32));
    mem_w32(c, out_va + 32u, (uint32_t)(fsz & 0xFFFFFFFFu));
    strncpy((char *)(c->mem + out_va + 44u), name, 259);
}

static int find_next_match(guest_find_t *gf, char *out_name, size_t out_sz) {
    struct dirent *ent;
    while ((ent = readdir(gf->dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (fnmatch(gf->pattern, ent->d_name, FNM_CASEFOLD) == 0) {
            strncpy(out_name, ent->d_name, out_sz - 1);
            out_name[out_sz - 1] = '\0';
            return 1;
        }
    }
    return 0;
}

static int find_next_match_dir2(guest_find_t *gf, char *out_name, size_t out_sz) {
    struct dirent *ent;
    while ((ent = readdir(gf->dir2)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (fnmatch(gf->pattern, ent->d_name, FNM_CASEFOLD) == 0) {
            strncpy(out_name, ent->d_name, out_sz - 1);
            out_name[out_sz - 1] = '\0';
            return 1;
        }
    }
    return 0;
}

static void win32_dispatch_named(CPU *c, const char *dll, const char *sym);

static void guest_wide_to_narrow(CPU *c, uint32_t va, char *out, size_t cap) {
    size_t j = 0;
    if (va) {
        for (uint32_t i = 0; ; i++) {
            uint16_t ch = mem_r16(c, va + 2u * i);
            if (!ch) break;
            if (ch < 0x80u) {
                if (j + 1u >= cap) break;
                out[j++] = (char)ch;
            } else if (ch < 0x800u) {
                if (j + 2u >= cap) break;
                out[j++] = (char)(0xC0u | (ch >> 6));
                out[j++] = (char)(0x80u | (ch & 0x3Fu));
            } else {
                if (j + 3u >= cap) break;
                out[j++] = (char)(0xE0u | (ch >> 12));
                out[j++] = (char)(0x80u | ((ch >> 6) & 0x3Fu));
                out[j++] = (char)(0x80u | (ch & 0x3Fu));
            }
        }
    }
    out[j] = 0;
}

/* Invoke another KERNEL32 shim below the current stack, preserving esp/eip. */
static uint32_t kernel32_nested(CPU *c, const char *target, const uint32_t *args, uint32_t nargs) {
    uint32_t base = c->esp, eip = c->eip;
    for (uint32_t i = nargs; i > 0; i--) push32(c, args[i - 1u]);
    push32(c, 0xDEADBEEFu);
    win32_dispatch_named(c, "KERNEL32.dll", target);
    c->esp = base;
    c->eip = eip;
    return c->eax;
}

static int kernel32_file_fd(uint32_t h) {
    if (h < 0x00010000u || h >= 0x00010000u + MAX_FILES || !g_files[h - 0x00010000u].used) return -1;
    return g_files[h - 0x00010000u].fd;
}

static uint32_t kernel32_locale_info(CPU *c, uint32_t type, uint32_t buf, int32_t cch) {
    const char *v = "";
    uint32_t num = 0;
    switch (type & 0xFFFFu) {
        case 0x0001: v = "0409"; num = 0x0409; break;       /* LOCALE_ILANGUAGE */
        case 0x0002: v = "English (United States)"; break;
        case 0x0003: v = "ENU"; break;
        case 0x0004: v = "English"; break;
        case 0x0005: v = "1"; num = 1; break;
        case 0x0006: v = "United States"; break;
        case 0x0007: v = "USA"; break;
        case 0x0008: v = "United States"; break;
        case 0x0009: v = "0409"; num = 0x0409; break;
        case 0x000A: v = "1"; num = 1; break;
        case 0x000B: v = "437"; num = 437; break;
        case 0x000E: v = "."; break;
        case 0x000F: v = ","; break;
        case 0x0010: v = "3;0"; break;
        case 0x0011: v = "2"; num = 2; break;
        case 0x0012: v = "0"; break;
        case 0x0014: v = "$"; break;
        case 0x0015: v = "USD"; break;
        case 0x0016: v = "."; break;
        case 0x0017: v = ","; break;
        case 0x0018: v = "3;0"; break;
        case 0x0019: v = "2"; num = 2; break;
        case 0x001D: v = "/"; break;
        case 0x001E: v = ":"; break;
        case 0x001F: v = "M/d/yyyy"; break;
        case 0x0020: v = "dddd, MMMM d, yyyy"; break;
        case 0x0028: v = "AM"; break;
        case 0x0029: v = "PM"; break;
        case 0x0050: v = ""; break;
        case 0x0051: v = "-"; break;
        case 0x0059: v = "en"; break;
        case 0x005A: v = "US"; break;
        case 0x005C: v = "en-US"; break;
        case 0x0067: v = "eng"; break;
        case 0x0068: v = "USA"; break;
        case 0x0079: v = "h:mm tt"; break;
        case 0x1001: v = "English"; break;
        case 0x1002: v = "United States"; break;
        case 0x1003: v = "h:mm:ss tt"; break;
        case 0x1004: v = "1252"; num = 1252; break;
        case 0x1009: v = "1"; num = 1; break;
        case 0x100A: v = "1"; num = 1; break;
        case 0x100C: v = "1"; num = 1; break;
        case 0x1010: v = "1"; num = 1; break;
        case 0x1011: v = "10000"; num = 10000; break;
        case 0x1012: v = "1"; num = 1; break;
        default: break;
    }
    if (cch < 0) { g_last_error = 87u; return 0; }
    if (type & 0x20000000u) { /* LOCALE_RETURN_NUMBER */
        if (cch == 0) return 2;
        if (cch < 2 || !buf) { g_last_error = 122u; return 0; }
        mem_w32(c, buf, num);
        return 2;
    }
    uint32_t n = (uint32_t)strlen(v) + 1u;
    if (cch == 0) return n;
    if ((uint32_t)cch < n || !buf) { g_last_error = 122u; return 0; }
    for (uint32_t i = 0; i < n; i++) mem_w16(c, buf + 2u * i, (uint8_t)v[i]);
    return n;
}

static void fill_find_data_w(CPU *c, uint32_t out_va, const char *dir_path, const char *name) {
    memset(c->mem + out_va, 0, 592); /* sizeof(WIN32_FIND_DATAW) */
    char full[768];
    snprintf(full, sizeof(full), "%s/%s", dir_path, name);
    struct stat st;
    uint32_t attr = 0x80u;
    uint64_t fsz = 0;
    if (stat(full, &st) == 0) {
        if (S_ISDIR(st.st_mode)) attr = 0x10u;
        fsz = (uint64_t)st.st_size;
    }
    mem_w32(c, out_va + 0u, attr);
    mem_w32(c, out_va + 28u, (uint32_t)(fsz >> 32));
    mem_w32(c, out_va + 32u, (uint32_t)fsz);
    for (uint32_t i = 0; i < 259u && name[i]; i++) mem_w16(c, out_va + 44u + 2u * i, (uint8_t)name[i]);
}

/* RA2_LOG=diag: stubbed resource/dialog entry points and process exit. */
static void diag_trace_api(CPU *c, const char *sym) {
    static const char *const names[] = {
        "FindResourceA", "DialogBoxParamA", "DialogBoxIndirectParamA", "CreateDialogParamA",
        "CreateDialogIndirectParamA", "EndDialog", "DestroyWindow", "ExitProcess",
    };
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        if (strcmp(sym, names[i]) == 0) {
            fprintf(stderr, "[diag] t=%u frame=%u %s ret=0x%08x a1=0x%08x a2=0x%08x a3=0x%08x a4=0x%08x stack=%08x,%08x,%08x,%08x,%08x,%08x,%08x,%08x\n",
                    (unsigned)ra2_hal_time_ms(), (unsigned)mem_r32(c, 0x00A8ED84u), sym, (unsigned)arg(c, 0),
                    (unsigned)arg(c, 1), (unsigned)arg(c, 2), (unsigned)arg(c, 3), (unsigned)arg(c, 4),
                    (unsigned)arg(c, 5), (unsigned)arg(c, 6), (unsigned)arg(c, 7), (unsigned)arg(c, 8),
                    (unsigned)arg(c, 9), (unsigned)arg(c, 10), (unsigned)arg(c, 11), (unsigned)arg(c, 12));
            return;
        }
    }
}

/* US keyboard layout used by MapVirtualKeyA and ToAscii. */
static const uint8_t g_kbd_vsc_to_vk[0x59] = {
    0x00, 0x1b, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36,
    0x37, 0x38, 0x39, 0x30, 0xbd, 0xbb, 0x08, 0x09,
    0x51, 0x57, 0x45, 0x52, 0x54, 0x59, 0x55, 0x49,
    0x4f, 0x50, 0xdb, 0xdd, 0x0d, 0xa2, 0x41, 0x53,
    0x44, 0x46, 0x47, 0x48, 0x4a, 0x4b, 0x4c, 0xba,
    0xde, 0xc0, 0xa0, 0xdc, 0x5a, 0x58, 0x43, 0x56,
    0x42, 0x4e, 0x4d, 0xbc, 0xbe, 0xbf, 0xa1, 0x6a,
    0xa4, 0x20, 0x14, 0x70, 0x71, 0x72, 0x73, 0x74,
    0x75, 0x76, 0x77, 0x78, 0x79, 0x90, 0x91, 0x24,
    0x26, 0x21, 0x6d, 0x25, 0x0c, 0x27, 0x6b, 0x23,
    0x28, 0x22, 0x2d, 0x2e, 0x2c, 0x00, 0xe2, 0x7a,
    0x7b,
};

static const uint8_t g_kbd_e0_to_vk[][2] = {
    { 0x1c, 0x0d }, { 0x1d, 0xa3 }, { 0x35, 0x6f }, { 0x37, 0x2c }, { 0x38, 0xa5 },
    { 0x46, 0x03 }, { 0x47, 0x24 }, { 0x48, 0x26 }, { 0x49, 0x21 }, { 0x4b, 0x25 },
    { 0x4d, 0x27 }, { 0x4f, 0x23 }, { 0x50, 0x28 }, { 0x51, 0x22 }, { 0x52, 0x2d },
    { 0x53, 0x2e }, { 0x5b, 0x5b }, { 0x5c, 0x5c }, { 0x5d, 0x5d },
};

/* Returns the translated character, or -1 when the key has no translation. */
static int kbd_vk_to_char(uint32_t vk, int shift, int ctrl, int caps) {
    static const char digits_shift[] = ")!@#$%^&*(";
    static const struct { uint8_t vk; char lo, hi; int8_t ctl; } oem[] = {
        { 0xba, ';', ':', -1 }, { 0xbb, '=', '+', -1 }, { 0xbc, ',', '<', -1 },
        { 0xbd, '-', '_', -1 }, { 0xbe, '.', '>', -1 }, { 0xbf, '/', '?', -1 },
        { 0xc0, '`', '~', -1 }, { 0xdb, '[', '{', 0x1b }, { 0xdc, '\\', '|', 0x1c },
        { 0xdd, ']', '}', 0x1d }, { 0xde, '\'', '"', -1 }, { 0xe2, '\\', '|', 0x1c },
    };
    if (vk >= 'A' && vk <= 'Z') {
        if (ctrl) return (int)(vk - 'A' + 1u);
        return (int)((shift != caps) ? vk : vk + 0x20u);
    }
    if (vk >= '0' && vk <= '9') {
        if (ctrl) {
            if (shift && vk == '2') return 0x00;
            if (shift && vk == '6') return 0x1e;
            return -1;
        }
        return shift ? digits_shift[vk - '0'] : (int)vk;
    }
    if (vk >= 0x60 && vk <= 0x69) return (shift || ctrl) ? -1 : (int)('0' + vk - 0x60u);
    for (size_t i = 0; i < sizeof(oem) / sizeof(oem[0]); i++) {
        if (oem[i].vk != vk) continue;
        if (ctrl) {
            if (shift) return vk == 0xbd ? 0x1f : -1;
            return oem[i].ctl;
        }
        return shift ? oem[i].hi : oem[i].lo;
    }
    int lo, ctl = -1;
    switch (vk) {
    case 0x03: lo = 0x03; ctl = 0x03; break; /* VK_CANCEL */
    case 0x08: lo = 0x08; ctl = 0x7f; break; /* VK_BACK */
    case 0x09: lo = 0x09; break;             /* VK_TAB */
    case 0x0d: lo = 0x0d; ctl = 0x0a; break; /* VK_RETURN */
    case 0x1b: lo = 0x1b; ctl = 0x1b; break; /* VK_ESCAPE */
    case 0x20: lo = 0x20; ctl = 0x20; break; /* VK_SPACE */
    case 0x6a: lo = '*'; break;              /* VK_MULTIPLY */
    case 0x6b: lo = '+'; break;              /* VK_ADD */
    case 0x6d: lo = '-'; break;              /* VK_SUBTRACT */
    case 0x6e: lo = '.'; break;              /* VK_DECIMAL */
    case 0x6f: lo = '/'; break;              /* VK_DIVIDE */
    default: return -1;
    }
    if (ctrl) return shift ? -1 : ctl;
    return lo;
}

static uint32_t kbd_map_virtual_key(uint32_t code, uint32_t type) {
    switch (type) {
    case 0: /* MAPVK_VK_TO_VSC */
    case 4: /* MAPVK_VK_TO_VSC_EX */ {
        static const uint8_t numpad[10] = { 0x2d, 0x23, 0x28, 0x22, 0x25, 0x0c, 0x27, 0x24, 0x26, 0x21 };
        if (code == 0 || code > 0xffu) return 0;
        if (code == 0x10) code = 0xa0;
        else if (code == 0x11) code = 0xa2;
        else if (code == 0x12) code = 0xa4;
        else if (code >= 0x60 && code <= 0x69) code = numpad[code - 0x60];
        else if (code == 0x6e) code = 0x2e;
        for (uint32_t i = 1; i < sizeof(g_kbd_vsc_to_vk); i++)
            if (g_kbd_vsc_to_vk[i] == code) return i;
        for (size_t i = 0; i < sizeof(g_kbd_e0_to_vk) / sizeof(g_kbd_e0_to_vk[0]); i++)
            if (g_kbd_e0_to_vk[i][1] == code)
                return type == 4 ? 0xe000u | g_kbd_e0_to_vk[i][0] : g_kbd_e0_to_vk[i][0];
        if (code == 0x13 && type == 4) return 0xe11du; /* VK_PAUSE */
        return 0;
    }
    case 1: /* MAPVK_VSC_TO_VK */
    case 3: /* MAPVK_VSC_TO_VK_EX */ {
        uint32_t vk = 0;
        if (code < sizeof(g_kbd_vsc_to_vk)) vk = g_kbd_vsc_to_vk[code];
        else if ((code & ~0xffu) == 0xe000u) {
            for (size_t i = 0; i < sizeof(g_kbd_e0_to_vk) / sizeof(g_kbd_e0_to_vk[0]); i++)
                if (g_kbd_e0_to_vk[i][0] == (code & 0xffu)) vk = g_kbd_e0_to_vk[i][1];
        } else if (code == 0xe11du) vk = 0x13;
        if (type == 1) {
            if (vk == 0xa0 || vk == 0xa1) vk = 0x10;
            else if (vk == 0xa2 || vk == 0xa3) vk = 0x11;
            else if (vk == 0xa4 || vk == 0xa5) vk = 0x12;
        }
        return vk;
    }
    case 2: { /* MAPVK_VK_TO_CHAR */
        if (code > 0xffu) return 0;
        if (code >= 'A' && code <= 'Z') return code;
        int ch = kbd_vk_to_char(code, 0, 0, 0);
        return ch < 0 ? 0u : (uint32_t)ch;
    }
    default:
        return 0;
    }
}

static const char *kbd_key_name(uint32_t lparam, char one[2]) {
    static const struct { uint16_t sc; const char *name; } names[] = {
        { 0x01, "Esc" }, { 0x0e, "Backspace" }, { 0x0f, "Tab" }, { 0x1c, "Enter" },
        { 0x1d, "Ctrl" }, { 0x2a, "Shift" }, { 0x36, "Right Shift" }, { 0x37, "Num *" },
        { 0x38, "Alt" }, { 0x39, "Space" }, { 0x3a, "Caps Lock" },
        { 0x3b, "F1" }, { 0x3c, "F2" }, { 0x3d, "F3" }, { 0x3e, "F4" }, { 0x3f, "F5" },
        { 0x40, "F6" }, { 0x41, "F7" }, { 0x42, "F8" }, { 0x43, "F9" }, { 0x44, "F10" },
        { 0x45, "Pause" }, { 0x46, "Scroll Lock" },
        { 0x47, "Num 7" }, { 0x48, "Num 8" }, { 0x49, "Num 9" }, { 0x4a, "Num -" },
        { 0x4b, "Num 4" }, { 0x4c, "Num 5" }, { 0x4d, "Num 6" }, { 0x4e, "Num +" },
        { 0x4f, "Num 1" }, { 0x50, "Num 2" }, { 0x51, "Num 3" }, { 0x52, "Num 0" },
        { 0x53, "Num Del" }, { 0x54, "Sys Req" }, { 0x57, "F11" }, { 0x58, "F12" },
        { 0x11c, "Num Enter" }, { 0x11d, "Right Ctrl" }, { 0x135, "Num /" },
        { 0x137, "Prnt Scrn" }, { 0x138, "Right Alt" }, { 0x145, "Num Lock" },
        { 0x146, "Break" }, { 0x147, "Home" }, { 0x148, "Up" }, { 0x149, "Page Up" },
        { 0x14b, "Left" }, { 0x14d, "Right" }, { 0x14f, "End" }, { 0x150, "Down" },
        { 0x151, "Page Down" }, { 0x152, "Insert" }, { 0x153, "Delete" },
        { 0x15b, "Left Windows" }, { 0x15c, "Right Windows" }, { 0x15d, "Application" },
    };
    uint32_t sc = (lparam >> 16) & 0x1ffu;
    if (lparam & 0x02000000u) { /* don't care about left/right */
        if (sc == 0x36) sc = 0x2a;
        else if (sc == 0x11d) sc = 0x1d;
        else if (sc == 0x138) sc = 0x38;
    }
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++)
        if (names[i].sc == sc) return names[i].name;
    uint32_t ch = kbd_map_virtual_key(kbd_map_virtual_key(sc & 0xffu, 1), 2);
    if (ch < 0x20u) return "";
    one[0] = (char)ch;
    one[1] = 0;
    return one;
}

static void win32_dispatch_named(CPU *c, const char *dll, const char *sym) {
    /* Guest busy waits and long loading stretches may only poll timers or do
     * file I/O without reaching a yield point. Observe a stop request here
     * without yielding, so guest scheduling is unchanged. */
    ra2_aot_check_stop();
    c->iat_count++;
    if (ra2_log_mask & RA2_LOG_DIAG) diag_trace_api(c, sym);
    if (ra2_log_mask & (RA2_LOG_STATS | RA2_LOG_IAT)) record_api(dll, sym);
    if (ra2_trace_iat) {
        fprintf(stderr, "[IAT #%llu] %s!%s (ret=0x%08x, a1=0x%08x, a2=0x%08x, a3=0x%08x)\n",
                (unsigned long long)c->iat_count, dll, sym,
                mem_r32(c, c->esp), arg(c, 1), arg(c, 2), arg(c, 3));
    }

    /* ======================== KERNEL32 ======================== */
    if (strcasecmp(dll, "KERNEL32.dll") == 0 || strcasecmp(dll, "KERNEL32") == 0) {
        /* One-time initialization. INIT_ONCE low bits: 0 = uninitialized,
         * 1 = synchronous init in progress, 2 = completed (context | 2), 3 = async init in progress. */
        if (strcmp(sym, "InitOnceInitialize") == 0) {
            uint32_t once = arg(c, 1);
            if (once) mem_w32(c, once, 0u);
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "InitOnceBeginInitialize") == 0) {
            uint32_t once = arg(c, 1), flags = arg(c, 2), pending = arg(c, 3), ctx = arg(c, 4);
            uint32_t ok = 0;
            if (!once || !pending || (flags & ~3u) || ((flags & 3u) == 3u)) {
                g_last_error = 87u; /* ERROR_INVALID_PARAMETER */
            } else {
                uint32_t v = mem_r32(c, once), state = v & 3u;
                if (state == 2u) {
                    mem_w32(c, pending, 0u);
                    if (ctx) mem_w32(c, ctx, v & ~3u);
                    ok = 1;
                } else if (flags & 1u) { /* INIT_ONCE_CHECK_ONLY */
                    mem_w32(c, pending, 1u);
                    g_last_error = 31u; /* ERROR_GEN_FAILURE */
                } else if ((state == 1u && (flags & 2u)) || (state == 3u && !(flags & 2u))) {
                    g_last_error = 87u;
                } else {
                    /* Uninitialized, async, or re-entered by the single guest thread. */
                    mem_w32(c, once, (flags & 2u) ? 3u : 1u);
                    mem_w32(c, pending, 1u);
                    ok = 1;
                }
            }
            stdcall_ret(c, 4, ok);
            return;
        }
        if (strcmp(sym, "InitOnceComplete") == 0) {
            uint32_t once = arg(c, 1), flags = arg(c, 2), ctx = arg(c, 3);
            uint32_t ok = 0;
            if (!once || (flags & ~6u) || (ctx & 3u) || ((flags & 4u) && (ctx || (flags & 2u)))) {
                g_last_error = 87u;
            } else {
                uint32_t state = mem_r32(c, once) & 3u;
                if (flags & 4u) { /* INIT_ONCE_INIT_FAILED */
                    mem_w32(c, once, 0u);
                    ok = 1;
                } else if (state == 1u || (state == 3u && (flags & 2u))) {
                    mem_w32(c, once, ctx | 2u);
                    ok = 1;
                } else {
                    g_last_error = 31u;
                }
            }
            stdcall_ret(c, 3, ok);
            return;
        }
        if (strcmp(sym, "InitOnceExecuteOnce") == 0) {
            uint32_t once = arg(c, 1), fn = arg(c, 2), param = arg(c, 3), ctx = arg(c, 4);
            uint32_t ok = 0;
            if (!once || !fn) {
                g_last_error = 87u;
            } else {
                uint32_t v = mem_r32(c, once);
                if ((v & 3u) == 2u) {
                    if (ctx) mem_w32(c, ctx, v & ~3u);
                    ok = 1;
                } else if ((v & 3u) == 3u) {
                    g_last_error = 87u;
                } else {
                    mem_w32(c, once, 1u);
                    uint32_t saved_esp = c->esp, saved_eip = c->eip;
                    uint32_t local_ctx = ctx;
                    if (!local_ctx) { push32(c, 0u); local_ctx = c->esp; }
                    else mem_w32(c, ctx, 0u);
                    push32(c, local_ctx);
                    push32(c, param);
                    push32(c, once);
                    push32(c, 0xDEADBEEFu);
                    ra2_dispatch_call(c, fn);
                    ok = c->eax;
                    uint32_t result_ctx = mem_r32(c, local_ctx);
                    c->esp = saved_esp;
                    c->eip = saved_eip;
                    if (ok && !(result_ctx & 3u)) {
                        mem_w32(c, once, result_ctx | 2u);
                        ok = 1;
                    } else {
                        if (ok) g_last_error = 87u;
                        mem_w32(c, once, 0u);
                        ok = 0;
                    }
                }
            }
            stdcall_ret(c, 4, ok);
            return;
        }

        /* Single-threaded SRW locks and condition variables. */
        if (strcmp(sym, "InitializeSRWLock") == 0 || strcmp(sym, "ReleaseSRWLockExclusive") == 0 ||
            strcmp(sym, "ReleaseSRWLockShared") == 0 || strcmp(sym, "InitializeConditionVariable") == 0) {
            uint32_t p = arg(c, 1);
            if (p) mem_w32(c, p, 0u);
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "AcquireSRWLockExclusive") == 0 || strcmp(sym, "AcquireSRWLockShared") == 0) {
            uint32_t p = arg(c, 1);
            if (p) mem_w32(c, p, 1u);
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "TryAcquireSRWLockExclusive") == 0 || strcmp(sym, "TryAcquireSRWLockShared") == 0) {
            uint32_t p = arg(c, 1);
            uint32_t ok = (p && mem_r32(c, p) == 0u) ? 1u : 0u;
            if (ok) mem_w32(c, p, 1u);
            stdcall_ret(c, 1, ok);
            return;
        }
        if (strcmp(sym, "WakeConditionVariable") == 0 || strcmp(sym, "WakeAllConditionVariable") == 0) {
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "SleepConditionVariableCS") == 0 || strcmp(sym, "SleepConditionVariableSRW") == 0) {
            /* No other guest thread can signal the condition. */
            g_last_error = 1460u; /* ERROR_TIMEOUT */
            stdcall_ret(c, strcmp(sym, "SleepConditionVariableCS") == 0 ? 3u : 4u, 0u);
            return;
        }
        if (strcmp(sym, "FlushProcessWriteBuffers") == 0) { stdcall_ret(c, 0, 0u); return; }
        if (strcmp(sym, "GetCurrentProcessorNumber") == 0) { stdcall_ret(c, 0, 0u); return; }
        if (strcmp(sym, "GetTickCount64") == 0) {
            uint64_t t = ra2_hal_time_ms();
            c->edx = (uint32_t)(t >> 32);
            stdcall_ret(c, 0, (uint32_t)t);
            return;
        }
        if (strcmp(sym, "GetSystemTimeAsFileTime") == 0 || strcmp(sym, "GetSystemTimePreciseAsFileTime") == 0) {
            uint32_t p = arg(c, 1);
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            uint64_t ft = ((uint64_t)ts.tv_sec + 11644473600ULL) * 10000000ULL + (uint64_t)ts.tv_nsec / 100ULL;
            if (p) mem_w64(c, p, ft);
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "EncodePointer") == 0 || strcmp(sym, "DecodePointer") == 0) {
            stdcall_ret(c, 1, arg(c, 1) ^ 0x5A5AC3C3u);
            return;
        }
        if (strcmp(sym, "IsDebuggerPresent") == 0) { stdcall_ret(c, 0, 0u); return; }
        if (strcmp(sym, "OutputDebugStringW") == 0) {
            char text[1024];
            guest_wide_to_narrow(c, arg(c, 1), text, sizeof(text));
            if (ra2_trace_iat) fprintf(stderr, "[OutputDebugStringW] %s\n", text);
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "WaitForSingleObjectEx") == 0) {
            uint32_t h = arg(c, 1);
            stdcall_ret(c, 3, ra2_kobj_wait(1u, &h, 0, arg(c, 2)));
            return;
        }
        if (strcmp(sym, "CreateEventExW") == 0) {
            /* CreateEventExW(attr, name, flags, access): flags 1 = manual reset, 2 = initial set */
            uint32_t fl = arg(c, 3);
            stdcall_ret(c, 4, ra2_kobj_create_event((fl & 1u) != 0u, (fl & 2u) != 0u));
            return;
        }
        
        if (strcmp(sym, "GetConsoleMode") == 0) {
            g_last_error = 6u; /* ERROR_INVALID_HANDLE: no console attached */
            stdcall_ret(c, 2, 0u);
            return;
        }
        if (strcmp(sym, "GetConsoleOutputCP") == 0) { stdcall_ret(c, 0, 1252u); return; }
        if (strcmp(sym, "WriteConsoleW") == 0) {
            uint32_t buf = arg(c, 2), n = arg(c, 3), written = arg(c, 4);
            for (uint32_t i = 0; buf && i < n; i++) {
                uint16_t ch = mem_r16(c, buf + 2u * i);
                fputc(ch < 128u ? (int)ch : '?', stderr);
            }
            if (written) mem_w32(c, written, n);
            stdcall_ret(c, 5, 1u);
            return;
        }
        if (strcmp(sym, "ReadConsoleW") == 0) {
            uint32_t nread = arg(c, 4);
            if (nread) mem_w32(c, nread, 0u);
            stdcall_ret(c, 5, 1u);
            return;
        }
        if (strcmp(sym, "SetStdHandle") == 0) { stdcall_ret(c, 2, 1u); return; }

        /* x86 SLIST_HEADER: Next (4), Depth (2), Sequence (2). */
        if (strcmp(sym, "InitializeSListHead") == 0) {
            uint32_t p = arg(c, 1);
            if (p) mem_w64(c, p, 0u);
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "InterlockedFlushSList") == 0) {
            uint32_t p = arg(c, 1), first = 0;
            if (p) {
                first = mem_r32(c, p);
                uint16_t seq = mem_r16(c, p + 6u);
                mem_w32(c, p, 0u);
                mem_w16(c, p + 4u, 0u);
                mem_w16(c, p + 6u, (uint16_t)(seq + 1u));
            }
            stdcall_ret(c, 1, first);
            return;
        }
        if (strcmp(sym, "InterlockedPushEntrySList") == 0) {
            uint32_t p = arg(c, 1), e = arg(c, 2);
            uint32_t first = mem_r32(c, p);
            mem_w32(c, e, first);
            mem_w32(c, p, e);
            mem_w16(c, p + 4u, (uint16_t)(mem_r16(c, p + 4u) + 1u));
            mem_w16(c, p + 6u, (uint16_t)(mem_r16(c, p + 6u) + 1u));
            stdcall_ret(c, 2, first);
            return;
        }
        if (strcmp(sym, "InterlockedPopEntrySList") == 0) {
            uint32_t p = arg(c, 1);
            uint32_t first = mem_r32(c, p);
            if (first) {
                mem_w32(c, p, mem_r32(c, first));
                mem_w16(c, p + 4u, (uint16_t)(mem_r16(c, p + 4u) - 1u));
                mem_w16(c, p + 6u, (uint16_t)(mem_r16(c, p + 6u) + 1u));
            }
            stdcall_ret(c, 1, first);
            return;
        }

        if (strcmp(sym, "GetModuleHandleExW") == 0) {
            uint32_t flags = arg(c, 1), name = arg(c, 2), out = arg(c, 3);
            uint32_t h = 0x00400000u;
            if (flags & 4u) { /* GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS */
                if (name >= 0x10000000u && name < 0x20000000u) h = 0x10000000u;
            } else if (name) {
                char nm[260];
                guest_wide_to_narrow(c, name, nm, sizeof(nm));
                const char *base = strrchr(nm, '\\');
                base = base ? base + 1 : nm;
                if (strncasecmp(base, "HTEsport", 8) == 0 || strncasecmp(base, "HTEsprtb", 8) == 0) h = 0x10000000u;
                else if (strncasecmp(base, "KERNEL32", 8) == 0) h = 0x7C800000u;
                else if (strncasecmp(base, "USER32", 6) == 0) h = 0x7E410000u;
                else if (strncasecmp(base, "WS2_32", 6) == 0 || strncasecmp(base, "WSOCK32", 7) == 0) h = 0x71AB0000u;
            }
            if (out) mem_w32(c, out, h);
            stdcall_ret(c, 3, out ? 1u : 0u);
            return;
        }

        if (strcmp(sym, "CreateFileW") == 0) {
            char path[1024];
            uint32_t wp = arg(c, 1);
            if (!wp) { g_last_error = 87u; stdcall_ret(c, 7, 0xFFFFFFFFu); return; }
            guest_wide_to_narrow(c, wp, path, sizeof(path));
            uint32_t a[7];
            for (uint32_t i = 0; i < 7u; i++) a[i] = arg(c, i + 1u);
            uint32_t saved = c->esp;
            uint32_t len = (uint32_t)strlen(path) + 1u;
            c->esp = (c->esp - len) & ~3u;
            a[0] = c->esp;
            memcpy(c->mem + a[0], path, len);
            uint32_t res = kernel32_nested(c, "CreateFileA", a, 7u);
            c->esp = saved;
            stdcall_ret(c, 7, res);
            return;
        }
        if (strcmp(sym, "GetFileSizeEx") == 0) {
            int fd = kernel32_file_fd(arg(c, 1));
            uint32_t out = arg(c, 2), ok = 0;
            struct stat st;
            if (fd < 0) g_last_error = 6u;
            else if (!out) g_last_error = 87u;
            else if (fstat(fd, &st) == 0) { mem_w64(c, out, (uint64_t)st.st_size); ok = 1; }
            stdcall_ret(c, 2, ok);
            return;
        }
        if (strcmp(sym, "SetFilePointerEx") == 0) {
            int fd = kernel32_file_fd(arg(c, 1));
            int64_t dist = (int64_t)(((uint64_t)arg(c, 3) << 32) | arg(c, 2));
            uint32_t out = arg(c, 4), method = arg(c, 5), ok = 0;
            if (fd < 0) g_last_error = 6u;
            else if (method > 2u) g_last_error = 87u;
            else {
                int whence = method == 1u ? SEEK_CUR : (method == 2u ? SEEK_END : SEEK_SET);
                off_t pos = lseek(fd, (off_t)dist, whence);
                if (pos < 0) g_last_error = 131u; /* ERROR_NEGATIVE_SEEK */
                else { if (out) mem_w64(c, out, (uint64_t)pos); ok = 1; }
            }
            stdcall_ret(c, 5, ok);
            return;
        }
        if (strcmp(sym, "SetEndOfFile") == 0) {
            int fd = kernel32_file_fd(arg(c, 1));
            uint32_t ok = 0;
            if (fd < 0) g_last_error = 6u;
            else {
                off_t pos = lseek(fd, 0, SEEK_CUR);
                if (pos >= 0 && ftruncate(fd, pos) == 0) ok = 1;
            }
            stdcall_ret(c, 1, ok);
            return;
        }
        if (strcmp(sym, "FlushFileBuffers") == 0) {
            uint32_t h = arg(c, 1);
            int fd = kernel32_file_fd(h);
            uint32_t ok = 0;
            if (fd >= 0) ok = (fsync(fd) == 0) ? 1u : 0u;
            else if (h >= 0x10u && h <= 0x12u) ok = 1;
            else g_last_error = 6u;
            stdcall_ret(c, 1, ok);
            return;
        }
        if (strcmp(sym, "FindFirstFileExW") == 0) {
            char path[1024], dir_part[1024], dir_alt[1024], base_buf[512];
            uint32_t out = arg(c, 3), res = 0xFFFFFFFFu;
            guest_wide_to_narrow(c, arg(c, 1), path, sizeof(path));
            resolve_find_dir(path, dir_part, sizeof(dir_part), dir_alt, sizeof(dir_alt), base_buf, sizeof(base_buf));
            const char *base_pat = base_buf;
            DIR *d = out ? opendir(dir_part) : NULL;
            DIR *d2 = NULL;
            if (out && dir_alt[0]) {
                d2 = opendir(dir_alt);
                if (!d && d2) { d = d2; d2 = NULL; snprintf(dir_part, sizeof(dir_part), "%s", dir_alt); dir_alt[0] = 0; }
            }
            g_last_error = 2u;
            if (d) {
                for (uint32_t i = 0; i < MAX_FINDS; i++) {
                    if (!g_finds[i].used) {
                        g_finds[i].used = 1;
                        g_finds[i].dir = d;
                        g_finds[i].dir2 = d2;
                        d2 = NULL;
                        snprintf(g_finds[i].dir_path, sizeof(g_finds[i].dir_path), "%s", dir_part);
                        snprintf(g_finds[i].dir2_path, sizeof(g_finds[i].dir2_path), "%s", dir_alt);
                        snprintf(g_finds[i].pattern, sizeof(g_finds[i].pattern), "%s", strcmp(base_pat, "*.*") == 0 ? "*" : base_pat);
                        char matched[260];
                        if (find_next_any(&g_finds[i], matched, sizeof(matched))) {
                            fill_find_data_w(c, out, dir_part, matched);
                            res = 0x00020000u + i;
                            g_last_error = 0;
                        } else {
                            find_close_dirs(&g_finds[i]);
                            g_finds[i].used = 0;
                        }
                        break;
                    }
                }
                if (res == 0xFFFFFFFFu) { closedir(d); if (d2) closedir(d2); }
            } else if (d2) {
                closedir(d2);
            }
            stdcall_ret(c, 6, res);
            return;
        }
        if (strcmp(sym, "FindNextFileW") == 0) {
            uint32_t h = arg(c, 1), out = arg(c, 2), ok = 0;
            char matched[260];
            if (out && h >= 0x00020000u && h < 0x00020000u + MAX_FINDS && g_finds[h - 0x00020000u].used &&
                find_next_any(&g_finds[h - 0x00020000u], matched, sizeof(matched))) {
                fill_find_data_w(c, out, g_finds[h - 0x00020000u].dir_path, matched);
                ok = 1;
            } else {
                g_last_error = 18u; /* ERROR_NO_MORE_FILES */
            }
            stdcall_ret(c, 2, ok);
            return;
        }

        /* Locale */
        if (strcmp(sym, "LCMapStringEx") == 0 || strcmp(sym, "CompareStringEx") == 0) {
            uint32_t a[6] = { 0x0409u, arg(c, 2), arg(c, 3), arg(c, 4), arg(c, 5), arg(c, 6) };
            uint32_t res = kernel32_nested(c, strcmp(sym, "LCMapStringEx") == 0 ? "LCMapStringW" : "CompareStringW", a, 6u);
            stdcall_ret(c, 9, res);
            return;
        }
        if (strcmp(sym, "GetLocaleInfoW") == 0 || strcmp(sym, "GetLocaleInfoEx") == 0) {
            uint32_t res = kernel32_locale_info(c, arg(c, 2), arg(c, 3), (int32_t)arg(c, 4));
            stdcall_ret(c, 4, res);
            return;
        }
        if (strcmp(sym, "GetUserDefaultLCID") == 0 || strcmp(sym, "GetSystemDefaultLCID") == 0) {
            stdcall_ret(c, 0, 0x0409u);
            return;
        }
        if (strcmp(sym, "IsValidLocale") == 0) {
            uint32_t lcid = arg(c, 1);
            uint32_t ok = (lcid == 0x0409u || lcid == 0x0400u || lcid == 0x0800u || lcid == 0u) ? 1u : 0u;
            stdcall_ret(c, 2, ok);
            return;
        }
        if (strcmp(sym, "EnumSystemLocalesW") == 0) {
            uint32_t fn = arg(c, 1);
            if (fn) {
                uint32_t saved = c->esp, saved_eip = c->eip;
                const char *loc = "00000409";
                c->esp -= 20u;
                uint32_t str = c->esp;
                for (uint32_t i = 0; i < 9u; i++) mem_w16(c, str + 2u * i, (uint8_t)loc[i]);
                push32(c, str);
                push32(c, 0xDEADBEEFu);
                ra2_dispatch_call(c, fn);
                c->esp = saved;
                c->eip = saved_eip;
            }
            stdcall_ret(c, 2, fn ? 1u : 0u);
            return;
        }
        if (strcmp(sym, "GetDateFormatW") == 0 || strcmp(sym, "GetTimeFormatW") == 0) {
            int is_date = strcmp(sym, "GetDateFormatW") == 0;
            uint32_t st_va = arg(c, 3), fmt_va = arg(c, 4), buf = arg(c, 5);
            int32_t cch = (int32_t)arg(c, 6);
            struct tm tm_val;
            time_t now = time(NULL);
            localtime_r(&now, &tm_val);
            if (st_va) {
                tm_val.tm_year = (int)mem_r16(c, st_va + 0u) - 1900;
                tm_val.tm_mon  = (int)mem_r16(c, st_va + 2u) - 1;
                tm_val.tm_wday = (int)mem_r16(c, st_va + 4u);
                tm_val.tm_mday = (int)mem_r16(c, st_va + 6u);
                tm_val.tm_hour = (int)mem_r16(c, st_va + 8u);
                tm_val.tm_min  = (int)mem_r16(c, st_va + 10u);
                tm_val.tm_sec  = (int)mem_r16(c, st_va + 12u);
            }
            char fmt[256], out[512];
            if (fmt_va) guest_wide_to_narrow(c, fmt_va, fmt, sizeof(fmt));
            else if (is_date) snprintf(fmt, sizeof(fmt), "%s", (arg(c, 2) & 2u) ? "dddd, MMMM d, yyyy" : "M/d/yyyy");
            else snprintf(fmt, sizeof(fmt), "%s", (arg(c, 2) & 2u) ? "h:mm tt" : "h:mm:ss tt");
            static const char *days[] = {"Sunday","Monday","Tuesday","Wednesday","Thursday","Friday","Saturday"};
            static const char *months[] = {"January","February","March","April","May","June","July","August","September","October","November","December"};
            size_t o = 0;
            for (size_t i = 0; fmt[i] && o < sizeof(out) - 32u; ) {
                char ch = fmt[i];
                if (ch == '\'') {
                    i++;
                    if (fmt[i] == '\'') { out[o++] = '\''; i++; continue; }
                    while (fmt[i] && fmt[i] != '\'' && o < sizeof(out) - 32u) out[o++] = fmt[i++];
                    if (fmt[i] == '\'') i++;
                    continue;
                }
                size_t n = 1;
                while (fmt[i + n] == ch) n++;
                char part[32];
                part[0] = 0;
                int handled = 1;
                int hour12 = tm_val.tm_hour % 12; if (!hour12) hour12 = 12;
                int wday = (tm_val.tm_wday >= 0 && tm_val.tm_wday < 7) ? tm_val.tm_wday : 0;
                int mon = (tm_val.tm_mon >= 0 && tm_val.tm_mon < 12) ? tm_val.tm_mon : 0;
                if (is_date && ch == 'd') {
                    if (n == 1) snprintf(part, sizeof(part), "%d", tm_val.tm_mday);
                    else if (n == 2) snprintf(part, sizeof(part), "%02d", tm_val.tm_mday);
                    else if (n == 3) snprintf(part, sizeof(part), "%.3s", days[wday]);
                    else snprintf(part, sizeof(part), "%s", days[wday]);
                } else if (is_date && ch == 'M') {
                    if (n == 1) snprintf(part, sizeof(part), "%d", mon + 1);
                    else if (n == 2) snprintf(part, sizeof(part), "%02d", mon + 1);
                    else if (n == 3) snprintf(part, sizeof(part), "%.3s", months[mon]);
                    else snprintf(part, sizeof(part), "%s", months[mon]);
                } else if (is_date && ch == 'y') {
                    if (n <= 2) snprintf(part, sizeof(part), "%02d", (tm_val.tm_year + 1900) % 100);
                    else snprintf(part, sizeof(part), "%d", tm_val.tm_year + 1900);
                } else if (!is_date && ch == 'h') snprintf(part, sizeof(part), n == 1 ? "%d" : "%02d", hour12);
                else if (!is_date && ch == 'H') snprintf(part, sizeof(part), n == 1 ? "%d" : "%02d", tm_val.tm_hour);
                else if (!is_date && ch == 'm') snprintf(part, sizeof(part), n == 1 ? "%d" : "%02d", tm_val.tm_min);
                else if (!is_date && ch == 's') snprintf(part, sizeof(part), n == 1 ? "%d" : "%02d", tm_val.tm_sec);
                else if (!is_date && ch == 't') {
                    const char *ap = tm_val.tm_hour < 12 ? "AM" : "PM";
                    if (n == 1) snprintf(part, sizeof(part), "%.1s", ap);
                    else snprintf(part, sizeof(part), "%s", ap);
                } else handled = 0;
                if (handled) {
                    size_t l = strlen(part);
                    memcpy(out + o, part, l);
                    o += l;
                    i += n;
                } else {
                    out[o++] = ch;
                    i++;
                }
            }
            out[o] = 0;
            uint32_t need = (uint32_t)o + 1u, res = need;
            if (cch < 0) { g_last_error = 87u; res = 0; }
            else if (cch > 0) {
                if ((uint32_t)cch < need || !buf) { g_last_error = 122u; res = 0; }
                else for (uint32_t i = 0; i < need; i++) mem_w16(c, buf + 2u * i, (uint8_t)out[i]);
            }
            stdcall_ret(c, 6, res);
            return;
        }

        if (strcmp(sym, "DllGetVersion") == 0) {
            uint32_t p = arg(c, 1);
            if (p) {
                mem_w32(c, p + 4u, 5u);  /* dwMajorVersion */
                mem_w32(c, p + 8u, 80u); /* dwMinorVersion */
                mem_w32(c, p + 12u, 0u); /* dwBuildNumber */
                mem_w32(c, p + 16u, 2u); /* DLLVER_PLATFORM_NT */
            }
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "GetVersion") == 0) {
            stdcall_ret(c, 0, 0x0A280105u); /* WinXP 5.1.2600 */
            return;
        }
        if (strcmp(sym, "GetVersionExA") == 0) {
            uint32_t p = arg(c, 1);
            if (p) {
                mem_w32(c, p + 4u, 5u);     /* dwMajorVersion */
                mem_w32(c, p + 8u, 1u);     /* dwMinorVersion */
                mem_w32(c, p + 12u, 2600u); /* dwBuildNumber */
                mem_w32(c, p + 16u, 2u);    /* VER_PLATFORM_WIN32_NT */
                c->mem[p + 20u] = 0;
            }
            stdcall_ret(c, 1, 1u);
            return;
        }
        if (strcmp(sym, "GetCommandLineA") == 0) {
            RA2_LOG(RA2_LOG_FILE, "    [CMD] GetCommandLineA(caller=0x%08x) -> '%s'\n", mem_r32(c, c->esp), (const char *)(c->mem + g_cmdline_a_va));
            stdcall_ret(c, 0, g_cmdline_a_va); return;
        }
        if (strcmp(sym, "GetCommandLineW") == 0) {
            RA2_LOG(RA2_LOG_FILE, "    [CMD] GetCommandLineW(caller=0x%08x) -> '%s'\n", mem_r32(c, c->esp), (const char *)(c->mem + g_cmdline_a_va));
            stdcall_ret(c, 0, g_cmdline_w_va); return;
        }
        if (strcmp(sym, "GetEnvironmentStrings") == 0 || strcmp(sym, "GetEnvironmentStringsA") == 0) {
            stdcall_ret(c, 0, g_env_a_va); return;
        }
        if (strcmp(sym, "GetEnvironmentStringsW") == 0) { stdcall_ret(c, 0, g_env_w_va); return; }
        if (strcmp(sym, "FreeEnvironmentStringsA") == 0 || strcmp(sym, "FreeEnvironmentStringsW") == 0) {
            stdcall_ret(c, 1, 1u); return;
        }
        if (strcmp(sym, "GetStartupInfoA") == 0 || strcmp(sym, "GetStartupInfoW") == 0) {
            uint32_t p = arg(c, 1);
            if (p) {
                memset(c->mem + p, 0, 68);
                mem_w32(c, p, 68u);
            }
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "GetModuleHandleA") == 0) {
            uint32_t name_va = arg(c, 1);
            if (name_va == 0) { stdcall_ret(c, 1, 0x00400000u); return; }
            const char *nm = (const char *)(c->mem + name_va);
            if (strncasecmp(nm, "HTEsport", 8) == 0 || strncasecmp(nm, "HTEsprtb", 8) == 0) {
                stdcall_ret(c, 1, 0x10000000u); return;
            }
            if (strncasecmp(nm, "KERNEL32", 8) == 0) { stdcall_ret(c, 1, 0x7C800000u); return; }
            if (strncasecmp(nm, "USER32", 6) == 0) { stdcall_ret(c, 1, 0x7E410000u); return; }
            if (strncasecmp(nm, "WS2_32", 6) == 0 || strncasecmp(nm, "WSOCK32", 7) == 0) { stdcall_ret(c, 1, 0x71AB0000u); return; }
            if (strncasecmp(nm, "COMCTL32", 8) == 0) { stdcall_ret(c, 1, 0x773D0000u); return; }
            stdcall_ret(c, 1, 0x00400000u);
            return;
        }
        if (strcmp(sym, "GetModuleHandleW") == 0) {
            uint32_t name_va = arg(c, 1);
            stdcall_ret(c, 1, name_va == 0 ? 0x00400000u : 0x7C800000u);
            return;
        }
        if (strcmp(sym, "GetModuleFileNameA") == 0) {
            uint32_t hmod = arg(c, 1), buf = arg(c, 2), sz = arg(c, 3);
            const char *src = (hmod == 0x10000000u) ? "C:\\HTRA2Game\\HTEsprtb.dll" : g_exe_path;
            RA2_LOG(RA2_LOG_FILE, "    [MOD] GetModuleFileNameA(caller=0x%08x, hmod=0x%08x) -> '%s'\n", mem_r32(c, c->esp), hmod, src);
            uint32_t len = (uint32_t)strlen(src);
            if (sz > 0) {
                uint32_t n = (len < sz - 1) ? len : (sz - 1);
                memcpy(c->mem + buf, src, n);
                c->mem[buf + n] = 0;
                len = n;
            }
            stdcall_ret(c, 3, len);
            return;
        }
        if (strcmp(sym, "GetModuleFileNameW") == 0) {
            uint32_t hmod = arg(c, 1), buf = arg(c, 2), sz = arg(c, 3);
            const char *src = (hmod == 0x10000000u) ? "C:\\HTRA2Game\\HTEsprtb.dll" : g_exe_path;
            RA2_LOG(RA2_LOG_FILE, "    [MOD] GetModuleFileNameW(caller=0x%08x, hmod=0x%08x) -> '%s'\n", mem_r32(c, c->esp), hmod, src);
            uint32_t len = (uint32_t)strlen(src);
            if (sz > 0) {
                uint32_t n = (len < sz - 1) ? len : (sz - 1);
                for (uint32_t i = 0; i < n; i++) mem_w16(c, buf + i * 2, (uint8_t)src[i]);
                mem_w16(c, buf + n * 2, 0);
                len = n;
            }
            stdcall_ret(c, 3, len);
            return;
        }
        if (strcmp(sym, "LoadLibraryA") == 0) {
            uint32_t name_va = arg(c, 1);
            const char *nm = name_va ? (const char *)(c->mem + name_va) : "";
            if (ra2_trace_iat) fprintf(stderr, "    LoadLibraryA(%s)\n", nm);
            if (strncasecmp(nm, "HTEsport", 8) == 0) { stdcall_ret(c, 1, 0x10000000u); return; }
            if (strncasecmp(nm, "USER32", 6) == 0) { stdcall_ret(c, 1, 0x7E410000u); return; }
            if (strncasecmp(nm, "WS2_32", 6) == 0 || strncasecmp(nm, "WSOCK32", 7) == 0) {
                stdcall_ret(c, 1, 0x71AB0000u); return;
            }
            if (strncasecmp(nm, "Bink", 4) == 0 || strncasecmp(nm, "Blowfish", 8) == 0) {
                stdcall_ret(c, 1, 0u); return; /* optional DLLs */
            }
            stdcall_ret(c, 1, 0x7C900000u);
            return;
        }
        if (strcmp(sym, "LoadLibraryExW") == 0) { stdcall_ret(c, 3, 0x7C900000u); return; }
        if (strcmp(sym, "FreeLibrary") == 0) { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "GetProcAddress") == 0) {
            uint32_t hmod = arg(c, 1), proc_va = arg(c, 2);
            if (proc_va < 0x10000u) {
                stdcall_ret(c, 2, 0u); return;
            }
            const char *pname = (const char *)(c->mem + proc_va);
            if (ra2_trace_iat) fprintf(stderr, "    GetProcAddress(0x%08x, %s)\n", hmod, pname);
            /* Known optional/XP+ probes that return NULL on older systems or can be stubbed */
            if (g_proc_count < MAX_PROCS) {
                uint32_t idx = g_proc_count++;
                const char *dname = (hmod == 0x7E410000u) ? "USER32.dll"
                                  : (hmod == 0x71AB0000u) ? "WS2_32.dll"
                                  : "KERNEL32.dll";
                strncpy(g_procs[idx].dll, dname, sizeof(g_procs[idx].dll) - 1);
                strncpy(g_procs[idx].sym, pname, sizeof(g_procs[idx].sym) - 1);
                stdcall_ret(c, 2, 0x7E000000u + idx * 4u);
                return;
            }
            stdcall_ret(c, 2, 0u);
            return;
        }

        /* Heap & Virtual Memory */
        if (strcmp(sym, "HeapCreate") == 0) { stdcall_ret(c, 3, 0x20000000u); return; }
        if (strcmp(sym, "HeapDestroy") == 0) { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "GetProcessHeap") == 0) { stdcall_ret(c, 0, 0x20000000u); return; }
        if (strcmp(sym, "HeapAlloc") == 0) {
            uint32_t flags = arg(c, 2), sz = arg(c, 3);
            stdcall_ret(c, 3, guest_heap_alloc(c, sz, (flags & 0x08u) != 0));
            return;
        }
        if (strcmp(sym, "inet_addr") == 0) {
            uint32_t ip_va = arg(c, 1);
            const char *ip = ip_va ? (const char *)(c->mem + ip_va) : "";
            in_addr_t a = inet_addr(ip);
            RA2_LOG(RA2_LOG_WSOCK, "[WSOCK] inet_addr('%s') -> 0x%08x\n", ip, (uint32_t)a);
            stdcall_ret(c, 1, (uint32_t)a);
            return;
        }
        if (strcmp(sym, "htons") == 0 || strcmp(sym, "ntohs") == 0) {
            stdcall_ret(c, 1, (uint32_t)htons((uint16_t)arg(c, 1)));
            return;
        }
        if (strcmp(sym, "htonl") == 0 || strcmp(sym, "ntohl") == 0) {
            stdcall_ret(c, 1, (uint32_t)htonl(arg(c, 1)));
            return;
        }
        if (strcmp(sym, "WSAGetLastError") == 0) {
            stdcall_ret(c, 0, g_wsa_last_error);
            return;
        }
        if (strcmp(sym, "HeapReAlloc") == 0) {
            uint32_t flags = arg(c, 2), ptr = arg(c, 3), sz = arg(c, 4);
            stdcall_ret(c, 4, guest_heap_realloc(c, ptr, sz, (flags & 0x08u) != 0));
            return;
        }
        if (strcmp(sym, "HeapFree") == 0) { stdcall_ret(c, 3, 1u); return; }
        if (strcmp(sym, "HeapSize") == 0) {
            stdcall_ret(c, 3, guest_heap_size(c, arg(c, 3)));
            return;
        }
        if (strcmp(sym, "HeapCompact") == 0) { stdcall_ret(c, 2, 0x10000000u); return; }
        if (strcmp(sym, "GlobalAlloc") == 0) {
            uint32_t flags = arg(c, 1), sz = arg(c, 2);
            stdcall_ret(c, 2, guest_heap_alloc(c, sz, (flags & 0x40u) != 0));
            return;
        }
        if (strcmp(sym, "GlobalFree") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "GlobalLock") == 0) { stdcall_ret(c, 1, arg(c, 1)); return; }
        if (strcmp(sym, "GlobalUnlock") == 0) { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "LocalAlloc") == 0) {
            uint32_t flags = arg(c, 1), sz = arg(c, 2);
            stdcall_ret(c, 2, guest_heap_alloc(c, sz, (flags & 0x40u) != 0));
            return;
        }
        if (strcmp(sym, "LocalFree") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "VirtualAlloc") == 0) {
            uint32_t addr = arg(c, 1), sz = arg(c, 2);
            if (sz > 0x70000000u) {
                stdcall_ret(c, 4, 0u);
                return;
            }
            uint32_t ps = (sz + 4095u) & ~4095u;
            if (ps == 0) ps = 4096u;
            if (addr != 0) {
                /* Commit or reserve at requested address inside 4GB arena */
                uint32_t base = addr & ~4095u;
                if (base < 0x00010000u || ps > 0xFFFFFFFFu - base) {
                    stdcall_ret(c, 4, 0u);
                    return;
                }
                stdcall_ret(c, 4, base);
                return;
            }
            if (g_valloc_ptr >= 0x70000000u || ps > 0x70000000u - g_valloc_ptr) {
                stdcall_ret(c, 4, 0u);
                return;
            }
            uint32_t ret = g_valloc_ptr;
            g_valloc_ptr += ps;
            memset(c->mem + ret, 0, ps);
            stdcall_ret(c, 4, ret);
            return;
        }
        if (strcmp(sym, "VirtualFree") == 0) {
            uint32_t addr = arg(c, 1), sz = arg(c, 2), ftype = arg(c, 3);
            /* Win32 MEM_DECOMMIT (0x4000) discards physical pages so a subsequent
             * VirtualAlloc(MEM_COMMIT) at the same address observes zeroed memory
             * (relied upon by MSVC6 SBH group decommit/recommit @ 0x007cfa41 / 0x007d02e2). */
            if ((ftype & 0x4000u) != 0u && sz != 0u &&
                addr >= 0x50000000u && addr < g_valloc_ptr) {
                uint32_t base = addr & ~4095u;
                uint64_t end64 = ((uint64_t)addr + (uint64_t)sz + 4095ull) & ~4095ull;
                uint32_t end = (end64 > (uint64_t)g_valloc_ptr) ? g_valloc_ptr : (uint32_t)end64;
                if (end > base) memset(c->mem + base, 0, end - base);
            }
            stdcall_ret(c, 3, 1u);
            return;
        }
        if (strcmp(sym, "VirtualProtect") == 0) {
            uint32_t oldp = arg(c, 4);
            if (oldp) mem_w32(c, oldp, 0x40u); /* PAGE_EXECUTE_READWRITE */
            stdcall_ret(c, 4, 1u);
            return;
        }
        if (strcmp(sym, "VirtualQuery") == 0) {
            uint32_t addr = arg(c, 1), buf = arg(c, 2), len = arg(c, 3);
            if (buf && len >= 28) {
                memset(c->mem + buf, 0, 28);
                mem_w32(c, buf + 0u, addr & ~4095u);
                mem_w32(c, buf + 4u, addr & ~4095u);
                mem_w32(c, buf + 8u, 0x40u);
                mem_w32(c, buf + 12u, 0x100000u);
                mem_w32(c, buf + 16u, 0x1000u); /* MEM_COMMIT */
                mem_w32(c, buf + 20u, 0x40u);
                mem_w32(c, buf + 24u, 0x20000u); /* MEM_PRIVATE */
                stdcall_ret(c, 3, 28u);
                return;
            }
            stdcall_ret(c, 3, 0u);
            return;
        }
        if (strcmp(sym, "GlobalMemoryStatus") == 0) {
            uint32_t p = arg(c, 1);
            if (p) {
                memset(c->mem + p, 0, 32);
                mem_w32(c, p + 0u, 32u);
                mem_w32(c, p + 4u, 25u);          /* dwMemoryLoad */
                mem_w32(c, p + 8u, 0x40000000u);  /* dwTotalPhys = 1GB */
                mem_w32(c, p + 12u, 0x30000000u); /* dwAvailPhys = 768MB */
                mem_w32(c, p + 16u, 0x7FFFFFFFu); /* dwTotalPageFile */
                mem_w32(c, p + 20u, 0x60000000u); /* dwAvailPageFile */
                mem_w32(c, p + 24u, 0x7FFFFFFFu); /* dwTotalVirtual */
                mem_w32(c, p + 28u, 0x60000000u); /* dwAvailVirtual */
            }
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "IsBadReadPtr") == 0 || strcmp(sym, "IsBadWritePtr") == 0) {
            uint32_t p = arg(c, 1);
            stdcall_ret(c, 2, (p == 0 || p < 0x10000u) ? 1u : 0u);
            return;
        }
        if (strcmp(sym, "IsBadCodePtr") == 0) {
            uint32_t p = arg(c, 1);
            stdcall_ret(c, 1, (p == 0 || p < 0x10000u) ? 1u : 0u);
            return;
        }

        /* TLS / FLS / Sync / Thread / Process */
        if (strcmp(sym, "TlsAlloc") == 0) {
            for (uint32_t i = 0; i < MAX_TLS; i++) {
                if (!g_tls_used[i]) { g_tls_used[i] = 1; ra2_threads_tls_clear_slot(i); stdcall_ret(c, 0, i); return; }
            }
            stdcall_ret(c, 0, 0xFFFFFFFFu);
            return;
        }
        if (strcmp(sym, "TlsFree") == 0) {
            uint32_t idx = arg(c, 1);
            if (idx < MAX_TLS) g_tls_used[idx] = 0;
            stdcall_ret(c, 1, 1u);
            return;
        }
        if (strcmp(sym, "TlsGetValue") == 0) {
            uint32_t idx = arg(c, 1);
            g_last_error = 0;
            stdcall_ret(c, 1, (idx < MAX_TLS) ? (*ra2_thread_tls(idx)) : 0u);
            return;
        }
        if (strcmp(sym, "TlsSetValue") == 0) {
            uint32_t idx = arg(c, 1), val = arg(c, 2);
            if (idx < MAX_TLS) (*ra2_thread_tls(idx)) = val;
            stdcall_ret(c, 2, 1u);
            return;
        }
        if (strcmp(sym, "FlsAlloc") == 0) {
            for (uint32_t i = 0; i < MAX_TLS; i++) {
                if (!g_tls_used[i]) { g_tls_used[i] = 1; ra2_threads_tls_clear_slot(i); stdcall_ret(c, 1, i); return; }
            }
            stdcall_ret(c, 1, 0xFFFFFFFFu);
            return;
        }
        if (strcmp(sym, "FlsFree") == 0) {
            uint32_t idx = arg(c, 1);
            if (idx < MAX_TLS) g_tls_used[idx] = 0;
            stdcall_ret(c, 1, 1u);
            return;
        }
        if (strcmp(sym, "FlsGetValue") == 0 || strcmp(sym, "FlsGetValue2") == 0) {
            uint32_t idx = arg(c, 1);
            stdcall_ret(c, 1, (idx < MAX_TLS) ? (*ra2_thread_tls(idx)) : 0u);
            return;
        }
        if (strcmp(sym, "FlsSetValue") == 0) {
            uint32_t idx = arg(c, 1), val = arg(c, 2);
            if (idx < MAX_TLS) (*ra2_thread_tls(idx)) = val;
            stdcall_ret(c, 2, 1u);
            return;
        }
        if (strcmp(sym, "InitializeCriticalSection") == 0) { ra2_cs_init(arg(c, 1)); stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "InitializeCriticalSectionAndSpinCount") == 0) { ra2_cs_init(arg(c, 1)); stdcall_ret(c, 2, 1u); return; }
        if (strcmp(sym, "InitializeCriticalSectionEx") == 0) { ra2_cs_init(arg(c, 1)); stdcall_ret(c, 3, 1u); return; }
        if (strcmp(sym, "EnterCriticalSection") == 0) { ra2_cs_enter(arg(c, 1)); stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "TryEnterCriticalSection") == 0) { stdcall_ret(c, 1, ra2_cs_try_enter(arg(c, 1)) ? 1u : 0u); return; }
        if (strcmp(sym, "LeaveCriticalSection") == 0) { ra2_cs_leave(arg(c, 1)); stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "DeleteCriticalSection") == 0) { ra2_cs_delete(arg(c, 1)); stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "InterlockedIncrement") == 0) {
            uint32_t p = arg(c, 1);
            uint32_t v = mem_r32(c, p) + 1u;
            mem_w32(c, p, v);
            stdcall_ret(c, 1, v);
            return;
        }
        if (strcmp(sym, "InterlockedDecrement") == 0) {
            uint32_t p = arg(c, 1);
            uint32_t v = mem_r32(c, p) - 1u;
            mem_w32(c, p, v);
            stdcall_ret(c, 1, v);
            return;
        }
        if (strcmp(sym, "InterlockedExchange") == 0) {
            uint32_t p = arg(c, 1), nv = arg(c, 2);
            uint32_t ov = mem_r32(c, p);
            mem_w32(c, p, nv);
            stdcall_ret(c, 2, ov);
            return;
        }
        if (strcmp(sym, "GetCurrentThreadId") == 0) { stdcall_ret(c, 0, ra2_thread_current_tid()); return; }
        if (strcmp(sym, "GetCurrentProcessId") == 0) { stdcall_ret(c, 0, 0x1000u); return; }
        if (strcmp(sym, "GetCurrentProcess") == 0) { stdcall_ret(c, 0, 0xFFFFFFFFu); return; }
        if (strcmp(sym, "GetCurrentThread") == 0) { stdcall_ret(c, 0, ra2_thread_current_handle()); return; }
        if (strcmp(sym, "SetThreadPriority") == 0) { stdcall_ret(c, 2, 1u); return; }
        if (strcmp(sym, "SetProcessAffinityMask") == 0) { stdcall_ret(c, 2, 1u); return; }
        if (strcmp(sym, "GetLastError") == 0) { stdcall_ret(c, 0, g_last_error); return; }
        if (strcmp(sym, "SetLastError") == 0) { g_last_error = arg(c, 1); stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "SetHandleCount") == 0) { stdcall_ret(c, 1, arg(c, 1)); return; }
        if (strcmp(sym, "SetUnhandledExceptionFilter") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "UnhandledExceptionFilter") == 0) { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "IsProcessorFeaturePresent") == 0) {
            uint32_t feat = arg(c, 1);
            /* Report x87 + CMOV + RDTSC, no SSE2/AVX needed */
            stdcall_ret(c, 1, (feat == 0 || feat == 1 || feat == 8) ? 1u : 0u);
            return;
        }
        if (strcmp(sym, "CreateMutexA") == 0 || strcmp(sym, "CreateMutexW") == 0) {
            char name[260];
            uint32_t name_va = arg(c, 3);
            name[0] = 0;
            if (name_va) {
                if (sym[11] == 'W') guest_wide_to_narrow(c, name_va, name, sizeof(name));
                else snprintf(name, sizeof(name), "%s", (const char *)(c->mem + name_va));
            }
            int existed = 0;
            uint32_t h = ra2_kobj_create_mutex_named(arg(c, 2) != 0u, name, &existed);
            g_last_error = existed ? 183u : 0u; /* ERROR_ALREADY_EXISTS */
            stdcall_ret(c, 3, h);
            return;
        }
        if (strcmp(sym, "OpenMutexA") == 0 || strcmp(sym, "OpenMutexW") == 0) {
            char name[260];
            uint32_t name_va = arg(c, 3);
            name[0] = 0;
            if (name_va) {
                if (sym[9] == 'W') guest_wide_to_narrow(c, name_va, name, sizeof(name));
                else snprintf(name, sizeof(name), "%s", (const char *)(c->mem + name_va));
            }
            uint32_t h = ra2_kobj_open_mutex(name);
            g_last_error = h ? 0u : 2u; /* ERROR_FILE_NOT_FOUND -> not already running */
            stdcall_ret(c, 3, h);
            return;
        }
        if (strcmp(sym, "ReleaseMutex") == 0) { stdcall_ret(c, 1, ra2_kobj_release_mutex(arg(c, 1)) ? 1u : 0u); return; }
        if (strcmp(sym, "CreateEventA") == 0 || strcmp(sym, "CreateEventW") == 0) {
            stdcall_ret(c, 4, ra2_kobj_create_event(arg(c, 2) != 0u, arg(c, 3) != 0u));
            return;
        }
        if (strcmp(sym, "SetEvent") == 0) { ra2_kobj_set_event(arg(c, 1)); stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "ResetEvent") == 0) { ra2_kobj_reset_event(arg(c, 1)); stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "CreateSemaphoreA") == 0 || strcmp(sym, "CreateSemaphoreW") == 0) {
            g_last_error = 0;
            stdcall_ret(c, 4, ra2_kobj_create_semaphore((int)arg(c, 2), (int)arg(c, 3)));
            return;
        }
        if (strcmp(sym, "ReleaseSemaphore") == 0) {
            int32_t prev = 0;
            int ok = ra2_kobj_release_semaphore(arg(c, 1), (int)arg(c, 2), &prev);
            if (ok && arg(c, 3)) mem_w32(c, arg(c, 3), (uint32_t)prev);
            stdcall_ret(c, 3, ok ? 1u : 0u);
            return;
        }
        if (strcmp(sym, "WaitForSingleObject") == 0) {
            uint32_t h = arg(c, 1);
            stdcall_ret(c, 2, ra2_kobj_wait(1u, &h, 0, arg(c, 2)));
            return;
        }
        if (strcmp(sym, "WaitForMultipleObjects") == 0) {
            uint32_t n = arg(c, 1), arr = arg(c, 2);
            uint32_t hs[64];
            if (n > 64u) n = 64u;
            for (uint32_t i = 0; i < n; i++) hs[i] = mem_r32(c, arr + 4u * i);
            stdcall_ret(c, 4, ra2_kobj_wait(n, hs, arg(c, 3) != 0u, arg(c, 4)));
            return;
        }
        if (strcmp(sym, "Sleep") == 0) { uint32_t ms = arg(c, 1); if (ms > 0u) com_hle_flush_present(c); stdcall_ret(c, 1, 0u); ra2_thread_sleep(ms); return; }
        if (strcmp(sym, "SleepEx") == 0) { uint32_t ms = arg(c, 1); if (ms > 0u) com_hle_flush_present(c); stdcall_ret(c, 2, 0u); ra2_thread_sleep(ms); return; }
        if (strcmp(sym, "SwitchToThread") == 0) { stdcall_ret(c, 0, 1u); ra2_thread_yield(); return; }
        if (strcmp(sym, "ResumeThread") == 0) { stdcall_ret(c, 1, ra2_thread_resume(arg(c, 1))); return; }
        if (strcmp(sym, "SuspendThread") == 0) { stdcall_ret(c, 1, ra2_thread_suspend(arg(c, 1))); return; }
        if (strcmp(sym, "ExitThread") == 0) { ra2_thread_exit_current(c, arg(c, 1)); stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "GetExitCodeThread") == 0) {
            int found = 0;
            uint32_t code = ra2_thread_exit_code(arg(c, 1), &found);
            if (arg(c, 2)) mem_w32(c, arg(c, 2), code);
            stdcall_ret(c, 2, found ? 1u : 0u);
            return;
        }
        if (strcmp(sym, "ExitProcess") == 0) {
            uint32_t code = arg(c, 1);
            fprintf(stderr, "[Win32] ExitProcess(%u)\n", code);
            ra2_halt(c, code, "ExitProcess");
            return;
        }
        if (strcmp(sym, "FatalExit") == 0) {
            uint32_t code = arg(c, 1);
            ra2_halt(c, code, "FatalExit");
            return;
        }
        if (strcmp(sym, "TerminateProcess") == 0) {
            uint32_t code = arg(c, 2);
            ra2_halt(c, code, "TerminateProcess");
            return;
        }

        /* Codepage / Locale / String Conversion */
        if (strcmp(sym, "GetACP") == 0 || strcmp(sym, "GetOEMCP") == 0) { stdcall_ret(c, 0, 1252u); return; }
        if (strcmp(sym, "IsValidCodePage") == 0) { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "AreFileApisANSI") == 0) { stdcall_ret(c, 0, 1u); return; }
        if (strcmp(sym, "GetCPInfo") == 0) {
            uint32_t p = arg(c, 2);
            if (p) {
                memset(c->mem + p, 0, 20);
                mem_w32(c, p, 1u); /* MaxCharSize = 1 */
                c->mem[p + 4] = '?';
            }
            stdcall_ret(c, 2, 1u);
            return;
        }
        if (strcmp(sym, "MultiByteToWideChar") == 0) {
            uint32_t src_va = arg(c, 3);
            int32_t src_len = (int32_t)arg(c, 4);
            uint32_t dst_va = arg(c, 5);
            int32_t dst_len = (int32_t)arg(c, 6);
            if (src_len < 0) src_len = (int32_t)strlen((const char *)(c->mem + src_va)) + 1;
            if (dst_len == 0) { stdcall_ret(c, 6, (uint32_t)src_len); return; }
            int32_t n = (src_len < dst_len) ? src_len : dst_len;
            for (int32_t i = 0; i < n; i++) {
                mem_w16(c, dst_va + (uint32_t)(i * 2), c->mem[src_va + (uint32_t)i]);
            }
            stdcall_ret(c, 6, (uint32_t)n);
            return;
        }
        if (strcmp(sym, "WideCharToMultiByte") == 0) {
            uint32_t src_va = arg(c, 3);
            int32_t src_len = (int32_t)arg(c, 4);
            uint32_t dst_va = arg(c, 5);
            int32_t dst_len = (int32_t)arg(c, 6);
            if (src_len < 0) {
                src_len = 0;
                while (mem_r16(c, src_va + (uint32_t)(src_len * 2)) != 0) src_len++;
                src_len++;
            }
            if (dst_len == 0) { stdcall_ret(c, 8, (uint32_t)src_len); return; }
            int32_t n = (src_len < dst_len) ? src_len : dst_len;
            for (int32_t i = 0; i < n; i++) {
                uint16_t ch = mem_r16(c, src_va + (uint32_t)(i * 2));
                c->mem[dst_va + (uint32_t)i] = (ch < 256) ? (uint8_t)ch : '?';
            }
            stdcall_ret(c, 8, (uint32_t)n);
            return;
        }
        if (strcmp(sym, "GetStringTypeW") == 0) {
            uint32_t info_type = arg(c, 1), src_va = arg(c, 2);
            int32_t cch = (int32_t)arg(c, 3);
            uint32_t out_va = arg(c, 4);
            if (cch < 0) { cch = 0; while (mem_r16(c, src_va + (uint32_t)(cch * 2)) != 0) cch++; cch++; }
            for (int32_t i = 0; i < cch; i++) {
                uint16_t ch = mem_r16(c, src_va + (uint32_t)(i * 2));
                uint16_t t = 0;
                if (info_type == 1 && ch < 128) {
                    if (isupper(ch)) t |= 0x0001u;
                    if (islower(ch)) t |= 0x0002u;
                    if (isdigit(ch)) t |= 0x0004u;
                    if (isspace(ch)) t |= 0x0008u;
                    if (ispunct(ch)) t |= 0x0010u;
                    if (iscntrl(ch)) t |= 0x0020u;
                    if (ch == ' ' || ch == '\t') t |= 0x0040u;
                    if (isxdigit(ch)) t |= 0x0080u;
                    if (isalpha(ch)) t |= 0x0100u;
                }
                mem_w16(c, out_va + (uint32_t)(i * 2), t);
            }
            stdcall_ret(c, 4, 1u);
            return;
        }
        if (strcmp(sym, "GetStringTypeA") == 0) {
            uint32_t info_type = arg(c, 2), src_va = arg(c, 3);
            int32_t cch = (int32_t)arg(c, 4);
            uint32_t out_va = arg(c, 5);
            if (cch < 0) cch = (int32_t)strlen((const char *)(c->mem + src_va)) + 1;
            for (int32_t i = 0; i < cch; i++) {
                uint8_t ch = c->mem[src_va + (uint32_t)i];
                uint16_t t = 0;
                if (info_type == 1 && ch < 128) {
                    if (isupper(ch)) t |= 0x0001u;
                    if (islower(ch)) t |= 0x0002u;
                    if (isdigit(ch)) t |= 0x0004u;
                    if (isspace(ch)) t |= 0x0008u;
                    if (ispunct(ch)) t |= 0x0010u;
                    if (iscntrl(ch)) t |= 0x0020u;
                    if (ch == ' ' || ch == '\t') t |= 0x0040u;
                    if (isxdigit(ch)) t |= 0x0080u;
                    if (isalpha(ch)) t |= 0x0100u;
                }
                mem_w16(c, out_va + (uint32_t)(i * 2), t);
            }
            stdcall_ret(c, 5, 1u);
            return;
        }
        if (strcmp(sym, "LCMapStringA") == 0) {
            uint32_t flags = arg(c, 2), src_va = arg(c, 3);
            int32_t src_len = (int32_t)arg(c, 4);
            uint32_t dst_va = arg(c, 5);
            int32_t dst_len = (int32_t)arg(c, 6);
            if (src_len < 0) src_len = (int32_t)strlen((const char *)(c->mem + src_va)) + 1;
            if (dst_len == 0) { stdcall_ret(c, 6, (uint32_t)src_len); return; }
            int32_t n = (src_len < dst_len) ? src_len : dst_len;
            for (int32_t i = 0; i < n; i++) {
                uint8_t ch = c->mem[src_va + (uint32_t)i];
                if (flags & 0x100u) ch = (uint8_t)tolower(ch);
                else if (flags & 0x200u) ch = (uint8_t)toupper(ch);
                c->mem[dst_va + (uint32_t)i] = ch;
            }
            stdcall_ret(c, 6, (uint32_t)n);
            return;
        }
        if (strcmp(sym, "LCMapStringW") == 0) {
            uint32_t flags = arg(c, 2), src_va = arg(c, 3);
            int32_t src_len = (int32_t)arg(c, 4);
            uint32_t dst_va = arg(c, 5);
            int32_t dst_len = (int32_t)arg(c, 6);
            if (src_len < 0) { src_len = 0; while (mem_r16(c, src_va + (uint32_t)(src_len * 2)) != 0) src_len++; src_len++; }
            if (dst_len == 0) { stdcall_ret(c, 6, (uint32_t)src_len); return; }
            int32_t n = (src_len < dst_len) ? src_len : dst_len;
            for (int32_t i = 0; i < n; i++) {
                uint16_t ch = mem_r16(c, src_va + (uint32_t)(i * 2));
                if (ch < 128) {
                    if (flags & 0x100u) ch = (uint16_t)tolower(ch);
                    else if (flags & 0x200u) ch = (uint16_t)toupper(ch);
                }
                mem_w16(c, dst_va + (uint32_t)(i * 2), ch);
            }
            stdcall_ret(c, 6, (uint32_t)n);
            return;
        }
        if (strcmp(sym, "CompareStringW") == 0) {
            uint32_t flags = arg(c, 2), s1 = arg(c, 3);
            int32_t n1 = (int32_t)arg(c, 4);
            uint32_t s2 = arg(c, 5);
            int32_t n2 = (int32_t)arg(c, 6);
            if (n1 < 0) { n1 = 0; while (mem_r16(c, s1 + (uint32_t)(n1 * 2)) != 0) n1++; }
            if (n2 < 0) { n2 = 0; while (mem_r16(c, s2 + (uint32_t)(n2 * 2)) != 0) n2++; }
            int32_t m = (n1 < n2) ? n1 : n2;
            int cmp = 0;
            for (int32_t i = 0; i < m; i++) {
                uint16_t a = mem_r16(c, s1 + (uint32_t)(i * 2));
                uint16_t b = mem_r16(c, s2 + (uint32_t)(i * 2));
                if (flags & 1u) { if (a < 128) a = (uint16_t)tolower(a); if (b < 128) b = (uint16_t)tolower(b); }
                if (a != b) { cmp = (a < b) ? -1 : 1; break; }
            }
            if (cmp == 0 && n1 != n2) cmp = (n1 < n2) ? -1 : 1;
            stdcall_ret(c, 6, (uint32_t)(cmp + 2)); /* CSTR_LESS_THAN=1, EQUAL=2, GREATER_THAN=3 */
            return;
        }
        if (strcmp(sym, "lstrlenA") == 0) {
            uint32_t p = arg(c, 1);
            stdcall_ret(c, 1, p ? (uint32_t)strlen((const char *)(c->mem + p)) : 0u);
            return;
        }
        if (strcmp(sym, "lstrcpyA") == 0) {
            uint32_t d = arg(c, 1), s = arg(c, 2);
            if (d && s) strcpy((char *)(c->mem + d), (const char *)(c->mem + s));
            stdcall_ret(c, 2, d);
            return;
        }
        if (strcmp(sym, "lstrcatA") == 0) {
            uint32_t d = arg(c, 1), s = arg(c, 2);
            if (d && s) { char *dp = (char *)(c->mem + d); const char *sp = (const char *)(c->mem + s); size_t dl = strlen(dp), sl = strlen(sp); memmove(dp + dl, sp, sl + 1); }
            stdcall_ret(c, 2, d);
            return;
        }
        if (strcmp(sym, "lstrcmpA") == 0) {
            uint32_t a = arg(c, 1), b = arg(c, 2);
            stdcall_ret(c, 2, (uint32_t)strcmp((const char *)(c->mem + a), (const char *)(c->mem + b)));
            return;
        }
        if (strcmp(sym, "lstrcmpiA") == 0) {
            uint32_t a = arg(c, 1), b = arg(c, 2);
            stdcall_ret(c, 2, (uint32_t)strcasecmp((const char *)(c->mem + a), (const char *)(c->mem + b)));
            return;
        }

        /* Time */
        if (strcmp(sym, "QueryPerformanceFrequency") == 0) {
            uint32_t p = arg(c, 1);
            if (p) mem_w64(c, p, ra2_hal_perf_freq());
            stdcall_ret(c, 1, 1u);
            return;
        }
        if (strcmp(sym, "QueryPerformanceCounter") == 0) {
            uint32_t p = arg(c, 1);
            if (p) mem_w64(c, p, ra2_hal_time_ns());
            stdcall_ret(c, 1, 1u);
            return;
        }
        if (strcmp(sym, "GetTickCount") == 0) {
            stdcall_ret(c, 0, ra2_hal_time_ms());
            return;
        }
        if (strcmp(sym, "GetSystemTime") == 0 || strcmp(sym, "GetLocalTime") == 0) {
            uint32_t p = arg(c, 1);
            time_t now = time(NULL);
            struct tm tm_val;
            if (strcmp(sym, "GetSystemTime") == 0) gmtime_r(&now, &tm_val);
            else localtime_r(&now, &tm_val);
            if (p) {
                mem_w16(c, p + 0u, (uint16_t)(tm_val.tm_year + 1900));
                mem_w16(c, p + 2u, (uint16_t)(tm_val.tm_mon + 1));
                mem_w16(c, p + 4u, (uint16_t)tm_val.tm_wday);
                mem_w16(c, p + 6u, (uint16_t)tm_val.tm_mday);
                mem_w16(c, p + 8u, (uint16_t)tm_val.tm_hour);
                mem_w16(c, p + 10u, (uint16_t)tm_val.tm_min);
                mem_w16(c, p + 12u, (uint16_t)tm_val.tm_sec);
                mem_w16(c, p + 14u, 0u);
            }
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "GetTimeZoneInformation") == 0) {
            uint32_t p = arg(c, 1);
            if (p) memset(c->mem + p, 0, 172);
            stdcall_ret(c, 1, 0u); /* TIME_ZONE_ID_UNKNOWN */
            return;
        }

        /* File & Stdio I/O */
        if (strcmp(sym, "GetStdHandle") == 0) {
            int32_t which = (int32_t)arg(c, 1);
            if (which == -10) { stdcall_ret(c, 1, 0x10u); return; }
            if (which == -11) { stdcall_ret(c, 1, 0x11u); return; }
            if (which == -12) { stdcall_ret(c, 1, 0x12u); return; }
            stdcall_ret(c, 1, 0xFFFFFFFFu);
            return;
        }
        if (strcmp(sym, "GetFileType") == 0) {
            uint32_t h = arg(c, 1);
            if (h == 0x10u || h == 0x11u || h == 0x12u) { stdcall_ret(c, 1, 2u); return; } /* FILE_TYPE_CHAR */
            if (h >= 0x00010000u && h < 0x00010000u + MAX_FILES) { stdcall_ret(c, 1, 1u); return; } /* FILE_TYPE_DISK */
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "CreateFileA") == 0) {
            uint32_t path_va = arg(c, 1);
            uint32_t access = arg(c, 2);
            uint32_t disp = arg(c, 5);
            const char *wpath = (const char *)(c->mem + path_va);
            char lpath[1024];

            int oflags = 0;
            int want_r = (access & 0x80000000u) != 0;
            int want_w = (access & 0x40000000u) != 0;
            int creates = (disp == 1 || disp == 2 || disp == 4);
            /* Writes (write access, CREATE_NEW/CREATE_ALWAYS/OPEN_ALWAYS,
             * TRUNCATE_EXISTING) always land in user_dir. */
            if (want_w || creates || disp == 5) {
                int copy_up = (disp == 3 || disp == 4 || disp == 5);
                ra2_fs_resolve_write(wpath, copy_up, lpath, sizeof(lpath));
            } else {
                normalize_win_path(wpath, lpath, sizeof(lpath));
            }
            if (want_r && want_w) oflags = O_RDWR;
            else if (want_w) oflags = O_WRONLY;
            else oflags = O_RDONLY;

            if (disp == 1) oflags |= O_CREAT | O_EXCL;       /* CREATE_NEW */
            else if (disp == 2) oflags |= O_CREAT | O_TRUNC; /* CREATE_ALWAYS */
            else if (disp == 4) oflags |= O_CREAT;           /* OPEN_ALWAYS */
            else if (disp == 5) oflags |= O_TRUNC;           /* TRUNCATE_EXISTING */

            int fd = open(lpath, oflags, 0644);
            
            if (fd < 0) {
                g_last_error = 2u; /* ERROR_FILE_NOT_FOUND */
                if (ra2_trace_iat) fprintf(stderr, "    CreateFileA('%s' -> '%s') FAILED (%s)\n", wpath, lpath, strerror(errno));
                stdcall_ret(c, 7, 0xFFFFFFFFu);
                return;
            }
            for (uint32_t i = 0; i < MAX_FILES; i++) {
                if (!g_files[i].used) {
                    g_files[i].used = 1;
                    g_files[i].fd = fd;
                    snprintf(g_files[i].path, sizeof(g_files[i].path), "%s", lpath);
                    if (ra2_trace_iat || (ra2_log_mask & RA2_LOG_FILE)) fprintf(stderr, "    [FILE] Open '%s' -> '%s' (h=0x%x)\n", wpath, lpath, 0x00010000u + i);
                    stdcall_ret(c, 7, 0x00010000u + i);
                    return;
                }
            }
            close(fd);
            stdcall_ret(c, 7, 0xFFFFFFFFu);
            return;
        }
        if (strcmp(sym, "ReadFile") == 0) {
            uint32_t h = arg(c, 1), buf = arg(c, 2), nbytes = arg(c, 3), nread_va = arg(c, 4);
            if (h < 0x00010000u || h >= 0x00010000u + MAX_FILES || !g_files[h - 0x00010000u].used) {
                if (nread_va) mem_w32(c, nread_va, 0);
                stdcall_ret(c, 5, 0u);
                return;
            }
            ssize_t r = read(g_files[h - 0x00010000u].fd, c->mem + buf, nbytes);
            if (r < 0) {
                if (nread_va) mem_w32(c, nread_va, 0);
                stdcall_ret(c, 5, 0u);
                return;
            }
            if (nread_va) mem_w32(c, nread_va, (uint32_t)r);
            stdcall_ret(c, 5, 1u);
            return;
        }
        if (strcmp(sym, "WriteFile") == 0) {
            uint32_t h = arg(c, 1), buf = arg(c, 2), nbytes = arg(c, 3), nwr_va = arg(c, 4);
            int fd = -1;
            if (h == 0x11u) fd = 1;
            else if (h == 0x12u) fd = 2;
            else if (h >= 0x00010000u && h < 0x00010000u + MAX_FILES && g_files[h - 0x00010000u].used) {
                fd = g_files[h - 0x00010000u].fd;
            }
            if (fd < 0) {
                if (nwr_va) mem_w32(c, nwr_va, 0);
                stdcall_ret(c, 5, 0u);
                return;
            }
            ssize_t w = write(fd, c->mem + buf, nbytes);
            if (w < 0) {
                if (nwr_va) mem_w32(c, nwr_va, 0);
                stdcall_ret(c, 5, 0u);
                return;
            }
            if (nwr_va) mem_w32(c, nwr_va, (uint32_t)w);
            stdcall_ret(c, 5, 1u);
            return;
        }
        if (strcmp(sym, "SetFilePointer") == 0) {
            uint32_t h = arg(c, 1);
            int32_t dist = (int32_t)arg(c, 2);
            uint32_t method = arg(c, 4);
            if (h < 0x00010000u || h >= 0x00010000u + MAX_FILES || !g_files[h - 0x00010000u].used) {
                stdcall_ret(c, 4, 0xFFFFFFFFu);
                return;
            }
            int whence = (method == 1) ? SEEK_CUR : (method == 2 ? SEEK_END : SEEK_SET);
            off_t pos = lseek(g_files[h - 0x00010000u].fd, dist, whence);
            stdcall_ret(c, 4, (pos < 0) ? 0xFFFFFFFFu : (uint32_t)pos);
            return;
        }
        if (strcmp(sym, "GetFileSize") == 0) {
            uint32_t h = arg(c, 1), hi_va = arg(c, 2);
            if (h < 0x00010000u || h >= 0x00010000u + MAX_FILES || !g_files[h - 0x00010000u].used) {
                stdcall_ret(c, 2, 0xFFFFFFFFu);
                return;
            }
            struct stat st;
            if (fstat(g_files[h - 0x00010000u].fd, &st) != 0) {
                stdcall_ret(c, 2, 0xFFFFFFFFu);
                return;
            }
            if (hi_va) mem_w32(c, hi_va, (uint32_t)((uint64_t)st.st_size >> 32));
            stdcall_ret(c, 2, (uint32_t)(st.st_size & 0xFFFFFFFFu));
            return;
        }
        if (strcmp(sym, "GetFileTime") == 0) {
            uint32_t p1 = arg(c, 2), p2 = arg(c, 3), p3 = arg(c, 4);
            if (p1) mem_w64(c, p1, 133000000000000000ULL);
            if (p2) mem_w64(c, p2, 133000000000000000ULL);
            if (p3) mem_w64(c, p3, 133000000000000000ULL);
            stdcall_ret(c, 4, 1u);
            return;
        }
        if (strcmp(sym, "CloseHandle") == 0) {
            uint32_t h = arg(c, 1);
            if (h >= 0x00010000u && h < 0x00010000u + MAX_FILES && g_files[h - 0x00010000u].used) {
                close(g_files[h - 0x00010000u].fd);
                g_files[h - 0x00010000u].used = 0;
            }
            ra2_kobj_close(h);
            stdcall_ret(c, 1, 1u);
            return;
        }
        if (strcmp(sym, "FindFirstFileA") == 0) {
            uint32_t pat_va = arg(c, 1), out_va = arg(c, 2);
            const char *wpat = (const char *)(c->mem + pat_va);
            char dir_part[1024], dir_alt[1024], base_buf[512];
            resolve_find_dir(wpat, dir_part, sizeof(dir_part), dir_alt, sizeof(dir_alt), base_buf, sizeof(base_buf));
            const char *base_pat = base_buf;
            DIR *d = opendir(dir_part);
            DIR *d2 = dir_alt[0] ? opendir(dir_alt) : NULL;
            if (!d && d2) { d = d2; d2 = NULL; snprintf(dir_part, sizeof(dir_part), "%s", dir_alt); }
            if (!d) { g_last_error = 2u; stdcall_ret(c, 2, 0xFFFFFFFFu); return; }
            for (uint32_t i = 0; i < MAX_FINDS; i++) {
                if (!g_finds[i].used) {
                    g_finds[i].used = 1;
                    g_finds[i].dir = d;
                    g_finds[i].dir2 = d2;
                    d2 = NULL;
                    snprintf(g_finds[i].dir_path, sizeof(g_finds[i].dir_path), "%s", dir_part);
                    snprintf(g_finds[i].dir2_path, sizeof(g_finds[i].dir2_path), "%s", dir_alt);
                    snprintf(g_finds[i].pattern, sizeof(g_finds[i].pattern), "%s", base_pat);
                    char matched[260];
                    if (find_next_any(&g_finds[i], matched, sizeof(matched))) {
                        fill_find_data(c, out_va, dir_part, matched);
                        stdcall_ret(c, 2, 0x00020000u + i);
                        return;
                    }
                    find_close_dirs(&g_finds[i]);
                    g_finds[i].used = 0;
                    g_last_error = 2u;
                    stdcall_ret(c, 2, 0xFFFFFFFFu);
                    return;
                }
            }
            closedir(d);
            if (d2) closedir(d2);
            stdcall_ret(c, 2, 0xFFFFFFFFu);
            return;
        }
        if (strcmp(sym, "FindNextFileA") == 0) {
            uint32_t h = arg(c, 1), out_va = arg(c, 2);
            if (h >= 0x00020000u && h < 0x00020000u + MAX_FINDS && g_finds[h - 0x00020000u].used) {
                guest_find_t *gf = &g_finds[h - 0x00020000u];
                char matched[260];
                if (find_next_any(gf, matched, sizeof(matched))) {
                    fill_find_data(c, out_va, gf->dir_path, matched);
                    stdcall_ret(c, 2, 1u);
                    return;
                }
            }
            g_last_error = 18u; /* ERROR_NO_MORE_FILES */
            stdcall_ret(c, 2, 0u);
            return;
        }
        if (strcmp(sym, "FindClose") == 0) {
            uint32_t h = arg(c, 1);
            if (h >= 0x00020000u && h < 0x00020000u + MAX_FINDS && g_finds[h - 0x00020000u].used) {
                find_close_dirs(&g_finds[h - 0x00020000u]);
                g_finds[h - 0x00020000u].used = 0;
            }
            stdcall_ret(c, 1, 1u);
            return;
        }
        if (strcmp(sym, "GetCurrentDirectoryA") == 0) {
            uint32_t sz = arg(c, 1), buf = arg(c, 2);
            const char *cwd = "C:\\HTRA2Game";
            uint32_t len = (uint32_t)strlen(cwd);
            if (buf && sz > len) memcpy(c->mem + buf, cwd, len + 1);
            stdcall_ret(c, 2, len);
            return;
        }
        if (strcmp(sym, "SetCurrentDirectoryA") == 0) { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "GetDriveTypeA") == 0) { stdcall_ret(c, 1, 3u); return; } /* DRIVE_FIXED */
        if (strcmp(sym, "GetDiskFreeSpaceExA") == 0) {
            uint32_t p1 = arg(c, 2), p2 = arg(c, 3), p3 = arg(c, 4);
            if (p1) mem_w64(c, p1, 10ULL << 30);
            if (p2) mem_w64(c, p2, 50ULL << 30);
            if (p3) mem_w64(c, p3, 10ULL << 30);
            stdcall_ret(c, 4, 1u);
            return;
        }
        if (strcmp(sym, "GetFileAttributesA") == 0) {
            char lpath[512];
            normalize_win_path((const char *)(c->mem + arg(c, 1)), lpath, sizeof(lpath));
            struct stat st;
            if (stat(lpath, &st) != 0) { g_last_error = 2u; stdcall_ret(c, 1, 0xFFFFFFFFu); return; }
            stdcall_ret(c, 1, S_ISDIR(st.st_mode) ? 0x10u : 0x80u);
            return;
        }
        if (strcmp(sym, "GetFullPathNameA") == 0) {
            uint32_t src = arg(c, 1), sz = arg(c, 2), dst = arg(c, 3), fp = arg(c, 4);
            const char *s = (const char *)(c->mem + src);
            char full[512];
            snprintf(full, sizeof(full), "C:\\HTRA2Game\\%s", s);
            uint32_t len = (uint32_t)strlen(full);
            if (dst && sz > len) {
                memcpy(c->mem + dst, full, len + 1);
                if (fp) {
                    char *sl = strrchr((char *)(c->mem + dst), '\\');
                    mem_w32(c, fp, sl ? (uint32_t)((uint8_t *)(sl + 1) - c->mem) : dst);
                }
            }
            stdcall_ret(c, 4, len);
            return;
        }
        if (strcmp(sym, "DeleteFileA") == 0) {
            /* Deletes only affect user_dir; game_dir stays read-only. */
            char lpath[1024];
            ra2_fs_resolve_write((const char *)(c->mem + arg(c, 1)), 0, lpath, sizeof(lpath));
            if (unlink(lpath) == 0) { stdcall_ret(c, 1, 1u); return; }
            if (!ra2_fs_overlay_active() || (errno != ENOENT && errno != ENOTDIR)) {
                g_last_error = 2u;
                stdcall_ret(c, 1, 0u);
                return;
            }
            /* Not present in user_dir: a game_dir file cannot be deleted. */
            char rpath[1024];
            normalize_win_path((const char *)(c->mem + arg(c, 1)), rpath, sizeof(rpath));
            struct stat st;
            if (stat(rpath, &st) == 0) g_last_error = 5u; /* ERROR_ACCESS_DENIED */
            else g_last_error = 2u;
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "CreateDirectoryA") == 0) {
            char lpath[1024];
            ra2_fs_resolve_write((const char *)(c->mem + arg(c, 1)), 0, lpath, sizeof(lpath));
            if (mkdir(lpath, 0755) == 0) { stdcall_ret(c, 2, 1u); return; }
            g_last_error = (errno == EEXIST) ? 183u : 3u;
            stdcall_ret(c, 2, 0u);
            return;
        }
        if (strcmp(sym, "OutputDebugStringA") == 0) {
            uint32_t p = arg(c, 1);
            if (p) fprintf(stderr, "[DebugString] %s", (const char *)(c->mem + p));
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (win32_dialog_handle_kernel32(c, sym)) return;
        if (strcmp(sym, "FindResourceA") == 0) { stdcall_ret(c, 3, 0u); return; }
        if (strcmp(sym, "LoadResource") == 0) { stdcall_ret(c, 2, 0u); return; }
        if (strcmp(sym, "LockResource") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "CreateThread") == 0) {
            uint32_t h = ra2_thread_create(c, arg(c, 2), arg(c, 3), arg(c, 4), arg(c, 5), arg(c, 6));
            stdcall_ret(c, 6, h);
            return;
        }
        if (strcmp(sym, "GetPrivateProfileStringA") == 0) {
            uint32_t def = arg(c, 3), buf = arg(c, 4), sz = arg(c, 5);
            const char *d = def ? (const char *)(c->mem + def) : "";
            uint32_t len = (uint32_t)strlen(d);
            if (buf && sz > 0) {
                uint32_t n = (len < sz - 1) ? len : (sz - 1);
                memcpy(c->mem + buf, d, n);
                c->mem[buf + n] = 0;
                len = n;
            }
            stdcall_ret(c, 6, len);
            return;
        }
        if (strcmp(sym, "GetPrivateProfileIntA") == 0) {
            stdcall_ret(c, 4, arg(c, 3)); /* return default */
            return;
        }
    }

    /* ======================== USER32 ======================== */
    if (strcasecmp(dll, "USER32.dll") == 0) {
        if (win32_dialog_handle_user32(c, sym, g_wndproc_va)) return;
        if (strcmp(sym, "GetSystemMetrics") == 0) {
            uint32_t idx = arg(c, 1);
            if (idx == 0) { stdcall_ret(c, 1, 1024u); return; } /* SM_CXSCREEN */
            if (idx == 1) { stdcall_ret(c, 1, 768u); return; }  /* SM_CYSCREEN */
            /* SM_MOUSEPRESENT: a pointing device is always available (mouse,
             * trackpad or touch mapped to mouse). Unverified whether this is
             * related to missing hover tooltips. */
            if (idx == 19) { stdcall_ret(c, 1, 1u); return; }
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "LoadIconA") == 0) { stdcall_ret(c, 2, 0x00050001u); return; }
        if (strcmp(sym, "LoadCursorA") == 0) {
            uint32_t name = arg(c, 2);
            uint32_t h = 0u;
            if (name != 0u) {
                pthread_mutex_lock(&g_cursor_lock);
                if (name < 0x10000u) h = cursor_load_locked(name);
                else h = cursor_load_locked(cursor_name_key((const char *)(c->mem + name)));
                pthread_mutex_unlock(&g_cursor_lock);
            }
            stdcall_ret(c, 2, h);
            return;
        }
        if (strcmp(sym, "RegisterClassA") == 0) {
            uint32_t wc_va = arg(c, 1);
            if (wc_va && !g_wndproc_va) {
                uint32_t wp = mem_r32(c, wc_va + 4u);
                if (wp) g_wndproc_va = wp;
            }
            RA2_LOG(RA2_LOG_COM, "[USER32] RegisterClassA(wndproc=0x%08x)\n", g_wndproc_va);
            stdcall_ret(c, 1, 0xC001u);
            return;
        }
        if (strcmp(sym, "CreateWindowExA") == 0) {
            uint32_t ex_style = arg(c, 1), cls_va = arg(c, 2), txt_va = arg(c, 3);
            uint32_t style    = arg(c, 4), rx = arg(c, 5), ry = arg(c, 6);
            uint32_t rw       = arg(c, 7), rh = arg(c, 8), parent = arg(c, 9);
            uint32_t menu_id  = arg(c, 10), hinst = arg(c, 11), lp_param = arg(c, 12);
            uint32_t hwnd     = 0x00060001u;
            stdcall_ret(c, 12, hwnd);
            /* gamemd-spawn.exe main WndProc (0x007775c0) constructs CCToolTip
             * ([0x00887368]) inside WM_CREATE (0x0077778d). Dispatch WM_NCCREATE
             * and WM_CREATE with a stack CREATESTRUCTA just like win32_dialog.c. */
            if (g_wndproc_va) {
                uint32_t cs_va = c->esp - 48u;
                c->esp = cs_va;
                mem_w32(c, cs_va +  0u, lp_param);
                mem_w32(c, cs_va +  4u, hinst);
                mem_w32(c, cs_va +  8u, menu_id);
                mem_w32(c, cs_va + 12u, parent);
                mem_w32(c, cs_va + 16u, rh);
                mem_w32(c, cs_va + 20u, rw);
                mem_w32(c, cs_va + 24u, ry);
                mem_w32(c, cs_va + 28u, rx);
                mem_w32(c, cs_va + 32u, style);
                mem_w32(c, cs_va + 36u, txt_va);
                mem_w32(c, cs_va + 40u, cls_va);
                mem_w32(c, cs_va + 44u, ex_style);
                (void)call_guest_wndproc(c, hwnd, 0x0081u /* WM_NCCREATE */, 0u, cs_va);
                uint32_t cr = call_guest_wndproc(c, hwnd, 0x0001u /* WM_CREATE */, 0u, cs_va);
                c->esp = cs_va + 48u;
                c->eax = (cr == 0xFFFFFFFFu) ? 0u : hwnd;
            }
            return;
        }
        if (strcmp(sym, "ShowWindow") == 0) {
            uint32_t hwnd = arg(c, 1);
            ra2_input_set_app_active(true);
            stdcall_ret(c, 2, 1u);
            if (g_wndproc_va) {
                call_guest_wndproc(c, hwnd, RA2_WM_ACTIVATEAPP, 1u, 0u);
            }
            return;
        }
        if (strcmp(sym, "UpdateWindow") == 0) { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "SetFocus") == 0) { stdcall_ret(c, 1, arg(c, 1)); return; }
        if (strcmp(sym, "SetForegroundWindow") == 0) { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "GetActiveWindow") == 0) { stdcall_ret(c, 0, 0x00060001u); return; }
        if (strcmp(sym, "SetCursor") == 0) {
            uint32_t h = arg(c, 1);
            pthread_mutex_lock(&g_cursor_lock);
            uint32_t prev = g_current_cursor;
            g_current_cursor = h;
            pthread_mutex_unlock(&g_cursor_lock);
            stdcall_ret(c, 1, prev);
            return;
        }
        if (strcmp(sym, "ShowCursor") == 0) {
            pthread_mutex_lock(&g_cursor_lock);
            if (arg(c, 1) != 0u) g_show_cursor_count++;
            else g_show_cursor_count--;
            int32_t cnt = g_show_cursor_count;
            pthread_mutex_unlock(&g_cursor_lock);
            stdcall_ret(c, 1, (uint32_t)cnt);
            return;
        }
        if (strcmp(sym, "RegisterHotKey") == 0) { stdcall_ret(c, 4, 1u); return; }
        if (strcmp(sym, "GetClientRect") == 0 || strcmp(sym, "GetWindowRect") == 0) {
            uint32_t r = arg(c, 2);
            if (r) { mem_w32(c, r, 0); mem_w32(c, r+4, 0); mem_w32(c, r+8, 1024); mem_w32(c, r+12, 768); }
            stdcall_ret(c, 2, 1u);
            return;
        }
        if (strcmp(sym, "DialogBoxParamA") == 0) {
            uint32_t tmpl = arg(c, 2);
            RA2_LOG(RA2_LOG_COM, "[USER32] DialogBoxParamA(tmpl=0x%x) -> 0\n", tmpl);
            stdcall_ret(c, 5, 0u);
            return;
        }
        if (strcmp(sym, "SetRect") == 0) {
            uint32_t r = arg(c, 1);
            if (r) { mem_w32(c, r, arg(c,2)); mem_w32(c, r+4, arg(c,3)); mem_w32(c, r+8, arg(c,4)); mem_w32(c, r+12, arg(c,5)); }
            stdcall_ret(c, 5, 1u);
            return;
        }
        if (strcmp(sym, "SendMessageA") == 0 || strcmp(sym, "SendMessageW") == 0) {
            uint32_t hwnd = arg(c, 1), msg = arg(c, 2), wp = arg(c, 3), lp = arg(c, 4);
            stdcall_ret(c, 4, 0u);
            if (g_wndproc_va) {
                c->eax = call_guest_wndproc(c, hwnd, msg, wp, lp);
            }
            return;
        }
        if (strcmp(sym, "PostMessageA") == 0 || strcmp(sym, "PostMessageW") == 0) {
            uint32_t hwnd = arg(c, 1), msg = arg(c, 2), wp = arg(c, 3), lp = arg(c, 4);
            win32_dialog_note_command(hwnd, msg, wp, lp);
            int ok = posted_push(hwnd ? hwnd : 0x00060001u, msg, wp, lp);
            stdcall_ret(c, 4, ok ? 1u : 0u);
            return;
        }
        if (strcmp(sym, "PeekMessageA") == 0) {
            uint32_t msg_va = arg(c, 1), hwnd_f = arg(c, 2), fmin = arg(c, 3), fmax = arg(c, 4), rm = arg(c, 5);
            bool do_rm = (rm & 0x0001u /* PM_REMOVE */) != 0u;
            com_hle_flush_present(c);
            ra2_thread_yield();
            if (g_ui_poll_cb) {
                (void)g_ui_poll_cb();
            } else {
                ra2_hal_tick();
            }
            /* Fair synthetic turn: prevent WM_TIMER / WM_PAINT starvation when
             * input or posted messages keep arriving without emptying the queue. */
            if (g_non_synth_removals >= RA2_SYNTH_FAIR_STREAK) {
                uint32_t shwnd = 0u, smsg = 0u, swp = 0u, slp = 0u;
                if (win32_dialog_poll_synthetic_msg(hwnd_f, fmin, fmax, do_rm,
                                                    &shwnd, &smsg, &swp, &slp)) {
                    if (do_rm) g_non_synth_removals = 0u;
                    if (msg_va) {
                        int32_t ptx = 0, pty = 0;
                        ra2_input_get_cursor_pos(&ptx, &pty);
                        mem_w32(c, msg_va + 0u, shwnd);
                        mem_w32(c, msg_va + 4u, smsg);
                        mem_w32(c, msg_va + 8u, swp);
                        mem_w32(c, msg_va + 12u, slp);
                        mem_w32(c, msg_va + 16u, (uint32_t)ra2_hal_time_ms());
                        mem_w32(c, msg_va + 20u, (uint32_t)ptx);
                        mem_w32(c, msg_va + 24u, (uint32_t)pty);
                    }
                    stdcall_ret(c, 5, 1u);
                    return;
                }
                g_non_synth_removals = 0u;
            }
            ra2_win32_msg_t m;
            for (;;) {
                if (!ra2_input_peek_message(&m, fmin, fmax, rm)) break;
                if (m.msg == 0x0200u /* WM_MOUSEMOVE */ && g_last_mm_valid &&
                    m.wparam == g_last_mm_wp && m.lparam == g_last_mm_lp &&
                    m.pt_x == g_last_mm_x && m.pt_y == g_last_mm_y) {
                    /* Coalesce stationary duplicate WM_MOUSEMOVE (e.g. sub-pixel
                     * hover/trackpad motion at the same integer game pixel) so
                     * ToolTipManager's 0x54544950 timer is not reset continuously. */
                    if (!do_rm) {
                        ra2_win32_msg_t discard;
                        (void)ra2_input_peek_message(&discard, fmin, fmax, rm | 0x0001u);
                    }
                    continue;
                }
                if (do_rm) {
                    if (m.msg == 0x0200u) {
                        g_last_mm_valid = true;
                        g_last_mm_wp    = m.wparam;
                        g_last_mm_lp    = m.lparam;
                        g_last_mm_x     = m.pt_x;
                        g_last_mm_y     = m.pt_y;
                    } else if ((m.msg >= 0x0201u && m.msg <= 0x020Eu) || m.msg == RA2_WM_ACTIVATEAPP) {
                        g_last_mm_valid = false;
                    }
                    if (++g_non_synth_removals == RA2_SYNTH_FAIR_STREAK) {
                        win32_dialog_advance_poll_epoch();
                    }
                }
                INPUT_TRACE("PeekMessageA", m.msg, m.wparam, m.lparam, m.pt_x, m.pt_y);
                if (msg_va) {
                    mem_w32(c, msg_va + 0u, 0x00060001u); /* hwnd */
                    mem_w32(c, msg_va + 4u, m.msg);
                    mem_w32(c, msg_va + 8u, m.wparam);
                    mem_w32(c, msg_va + 12u, m.lparam);
                    mem_w32(c, msg_va + 16u, m.time_ms);
                    mem_w32(c, msg_va + 20u, (uint32_t)m.pt_x);
                    mem_w32(c, msg_va + 24u, (uint32_t)m.pt_y);
                }
                stdcall_ret(c, 5, 1u);
                return;
            }
            {
                posted_msg_t pm;
                wsock_collect_async_events();
                if (posted_fetch(hwnd_f, fmin, fmax, do_rm, &pm)) {
                    if (do_rm && ++g_non_synth_removals == RA2_SYNTH_FAIR_STREAK) {
                        win32_dialog_advance_poll_epoch();
                    }
                    if (msg_va) {
                        int32_t ptx = 0, pty = 0;
                        ra2_input_get_cursor_pos(&ptx, &pty);
                        mem_w32(c, msg_va + 0u, pm.hwnd);
                        mem_w32(c, msg_va + 4u, pm.msg);
                        mem_w32(c, msg_va + 8u, pm.wp);
                        mem_w32(c, msg_va + 12u, pm.lp);
                        mem_w32(c, msg_va + 16u, (uint32_t)ra2_hal_time_ms());
                        mem_w32(c, msg_va + 20u, (uint32_t)ptx);
                        mem_w32(c, msg_va + 24u, (uint32_t)pty);
                    }
                    stdcall_ret(c, 5, 1u);
                    return;
                }
            }
            g_non_synth_removals = 0u;
            {
                uint32_t shwnd = 0u, smsg = 0u, swp = 0u, slp = 0u;
                if (win32_dialog_poll_synthetic_msg(hwnd_f, fmin, fmax, do_rm,
                                                    &shwnd, &smsg, &swp, &slp)) {
                    if (msg_va) {
                        int32_t ptx = 0, pty = 0;
                        ra2_input_get_cursor_pos(&ptx, &pty);
                        mem_w32(c, msg_va + 0u, shwnd);
                        mem_w32(c, msg_va + 4u, smsg);
                        mem_w32(c, msg_va + 8u, swp);
                        mem_w32(c, msg_va + 12u, slp);
                        mem_w32(c, msg_va + 16u, (uint32_t)ra2_hal_time_ms());
                        mem_w32(c, msg_va + 20u, (uint32_t)ptx);
                        mem_w32(c, msg_va + 24u, (uint32_t)pty);
                    }
                    stdcall_ret(c, 5, 1u);
                    return;
                }
            }
            stdcall_ret(c, 5, 0u);
            return;
        }
        if (strcmp(sym, "GetMessageA") == 0) {
            uint32_t msg_va = arg(c, 1), hwnd_f = arg(c, 2), fmin = arg(c, 3), fmax = arg(c, 4);
            com_hle_flush_present(c);
            ra2_thread_yield();
            if (g_ui_poll_cb) {
                (void)g_ui_poll_cb();
            } else {
                ra2_hal_tick();
            }
            if (g_non_synth_removals >= RA2_SYNTH_FAIR_STREAK) {
                uint32_t shwnd = 0u, smsg = 0u, swp = 0u, slp = 0u;
                if (win32_dialog_poll_synthetic_msg(hwnd_f, fmin, fmax, true,
                                                    &shwnd, &smsg, &swp, &slp)) {
                    g_non_synth_removals = 0u;
                    if (msg_va) {
                        int32_t ptx = 0, pty = 0;
                        ra2_input_get_cursor_pos(&ptx, &pty);
                        mem_w32(c, msg_va + 0u, shwnd);
                        mem_w32(c, msg_va + 4u, smsg);
                        mem_w32(c, msg_va + 8u, swp);
                        mem_w32(c, msg_va + 12u, slp);
                        mem_w32(c, msg_va + 16u, (uint32_t)ra2_hal_time_ms());
                        mem_w32(c, msg_va + 20u, (uint32_t)ptx);
                        mem_w32(c, msg_va + 24u, (uint32_t)pty);
                    }
                    stdcall_ret(c, 4, 1u);
                    return;
                }
                g_non_synth_removals = 0u;
            }
            ra2_win32_msg_t m;
            for (;;) {
                if (!ra2_input_peek_message(&m, fmin, fmax, 0x0001u /* PM_REMOVE */)) break;
                if (m.msg == 0x0200u /* WM_MOUSEMOVE */ && g_last_mm_valid &&
                    m.wparam == g_last_mm_wp && m.lparam == g_last_mm_lp &&
                    m.pt_x == g_last_mm_x && m.pt_y == g_last_mm_y) {
                    continue;
                }
                if (m.msg == 0x0200u) {
                    g_last_mm_valid = true;
                    g_last_mm_wp    = m.wparam;
                    g_last_mm_lp    = m.lparam;
                    g_last_mm_x     = m.pt_x;
                    g_last_mm_y     = m.pt_y;
                } else if ((m.msg >= 0x0201u && m.msg <= 0x020Eu) || m.msg == RA2_WM_ACTIVATEAPP) {
                    g_last_mm_valid = false;
                }
                if (++g_non_synth_removals == RA2_SYNTH_FAIR_STREAK) {
                    win32_dialog_advance_poll_epoch();
                }
                INPUT_TRACE("GetMessageA", m.msg, m.wparam, m.lparam, m.pt_x, m.pt_y);
                if (msg_va) {
                    mem_w32(c, msg_va + 0u, 0x00060001u);
                    mem_w32(c, msg_va + 4u, m.msg);
                    mem_w32(c, msg_va + 8u, m.wparam);
                    mem_w32(c, msg_va + 12u, m.lparam);
                    mem_w32(c, msg_va + 16u, m.time_ms);
                    mem_w32(c, msg_va + 20u, (uint32_t)m.pt_x);
                    mem_w32(c, msg_va + 24u, (uint32_t)m.pt_y);
                }
                stdcall_ret(c, 4, (m.msg == RA2_WM_QUIT) ? 0u : 1u);
                return;
            }
            {
                posted_msg_t pm;
                wsock_collect_async_events();
                if (posted_fetch(hwnd_f, fmin, fmax, 1, &pm)) {
                    if (++g_non_synth_removals == RA2_SYNTH_FAIR_STREAK) {
                        win32_dialog_advance_poll_epoch();
                    }
                    if (msg_va) {
                        int32_t ptx = 0, pty = 0;
                        ra2_input_get_cursor_pos(&ptx, &pty);
                        mem_w32(c, msg_va + 0u, pm.hwnd);
                        mem_w32(c, msg_va + 4u, pm.msg);
                        mem_w32(c, msg_va + 8u, pm.wp);
                        mem_w32(c, msg_va + 12u, pm.lp);
                        mem_w32(c, msg_va + 16u, (uint32_t)ra2_hal_time_ms());
                        mem_w32(c, msg_va + 20u, (uint32_t)ptx);
                        mem_w32(c, msg_va + 24u, (uint32_t)pty);
                    }
                    stdcall_ret(c, 4, 1u);
                    return;
                }
            }
            g_non_synth_removals = 0u;
            {
                uint32_t shwnd = 0u, smsg = 0u, swp = 0u, slp = 0u;
                win32_dialog_advance_poll_epoch();
                if (win32_dialog_poll_synthetic_msg(hwnd_f, fmin, fmax, true,
                                                    &shwnd, &smsg, &swp, &slp)) {
                    if (msg_va) {
                        int32_t ptx = 0, pty = 0;
                        ra2_input_get_cursor_pos(&ptx, &pty);
                        mem_w32(c, msg_va + 0u, shwnd);
                        mem_w32(c, msg_va + 4u, smsg);
                        mem_w32(c, msg_va + 8u, swp);
                        mem_w32(c, msg_va + 12u, slp);
                        mem_w32(c, msg_va + 16u, (uint32_t)ra2_hal_time_ms());
                        mem_w32(c, msg_va + 20u, (uint32_t)ptx);
                        mem_w32(c, msg_va + 24u, (uint32_t)pty);
                    }
                    stdcall_ret(c, 4, 1u);
                    return;
                }
            }
            stdcall_ret(c, 4, 0u);
            return;
        }
        if (strcmp(sym, "GetCursorPos") == 0) {
            uint32_t pt_va = arg(c, 1);
            int32_t x = 0, y = 0;
            ra2_input_get_cursor_pos(&x, &y);
            if (ra2_log_mask & RA2_LOG_INPUT) {
                static uint32_t cursor_calls;
                if ((cursor_calls++ % 120u) == 0u)
                    fprintf(stderr, "[input] GetCursorPos #%u -> (%d,%d)\n", (unsigned)cursor_calls, (int)x, (int)y);
            }
            if (pt_va) { mem_w32(c, pt_va, (uint32_t)x); mem_w32(c, pt_va + 4u, (uint32_t)y); }
            stdcall_ret(c, 1, 1u);
            return;
        }
        if (strcmp(sym, "SetCursorPos") == 0) {
            g_last_mm_valid = false;
            ra2_input_set_cursor_pos((int32_t)arg(c, 1), (int32_t)arg(c, 2));
            stdcall_ret(c, 2, 1u);
            return;
        }
        if (strcmp(sym, "TranslateMessage") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "DispatchMessageA") == 0) {
            uint32_t msg_va = arg(c, 1);
            uint32_t hwnd = msg_va ? mem_r32(c, msg_va + 0u) : 0x00060001u;
            uint32_t msg  = msg_va ? mem_r32(c, msg_va + 4u) : 0u;
            uint32_t wp   = msg_va ? mem_r32(c, msg_va + 8u) : 0u;
            uint32_t lp   = msg_va ? mem_r32(c, msg_va + 12u) : 0u;
            stdcall_ret(c, 1, 0u);
            if ((ra2_log_mask & RA2_LOG_INPUT) && input_msg_is_traced(msg))
                fprintf(stderr, "[input] DispatchMessageA msg=0x%04x wp=0x%08x lp=0x%08x wndproc=0x%08x\n",
                        (unsigned)msg, (unsigned)wp, (unsigned)lp, (unsigned)g_wndproc_va);
            if (msg && msg_va && msg >= 0x0200u && msg <= 0x020Eu) {
                win32_dialog_synth_cursor_msgs(c, hwnd, msg,
                                               (int32_t)mem_r32(c, msg_va + 20u),
                                               (int32_t)mem_r32(c, msg_va + 24u));
            }
            if (msg && win32_dialog_is_managed_hwnd(hwnd)) {
                c->eax = win32_dialog_dispatch_msg(c, hwnd, msg, wp, lp);
            } else if (win32_dialog_is_dead_hwnd(hwnd)) {
                /* Destroyed dialog/child HWND: drop rather than routing to main wndproc */
                c->eax = 0u;
            } else if (g_wndproc_va && msg) {
                c->eax = call_guest_wndproc(c, hwnd, msg, wp, lp);
            }
            return;
        }
        if (strcmp(sym, "GetMenu") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "GetCapture") == 0) { stdcall_ret(c, 0, 0u); return; }
        if (strcmp(sym, "SetCapture") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "ReleaseCapture") == 0) { stdcall_ret(c, 0, 1u); return; }
        if (strcmp(sym, "SetTimer") == 0) { stdcall_ret(c, 4, arg(c, 2) ? arg(c, 2) : 1u); return; }
        if (strcmp(sym, "KillTimer") == 0) { stdcall_ret(c, 2, 1u); return; }
        if (strcmp(sym, "ClientToScreen") == 0 || strcmp(sym, "ScreenToClient") == 0) { stdcall_ret(c, 2, 1u); return; }
        if (strcmp(sym, "InvalidateRect") == 0) { stdcall_ret(c, 3, 1u); return; }
        if (strcmp(sym, "ValidateRect") == 0) { stdcall_ret(c, 2, 1u); return; }
        if (strcmp(sym, "GetUpdateRect") == 0) { stdcall_ret(c, 3, 0u); return; }
        if (strcmp(sym, "IntersectRect") == 0) {
            uint32_t dst = arg(c, 1), r1 = arg(c, 2), r2 = arg(c, 3);
            if (dst && r1 && r2) {
                int32_t l = (int32_t)mem_r32(c, r1) > (int32_t)mem_r32(c, r2) ? (int32_t)mem_r32(c, r1) : (int32_t)mem_r32(c, r2);
                int32_t t = (int32_t)mem_r32(c, r1+4) > (int32_t)mem_r32(c, r2+4) ? (int32_t)mem_r32(c, r1+4) : (int32_t)mem_r32(c, r2+4);
                int32_t r = (int32_t)mem_r32(c, r1+8) < (int32_t)mem_r32(c, r2+8) ? (int32_t)mem_r32(c, r1+8) : (int32_t)mem_r32(c, r2+8);
                int32_t b = (int32_t)mem_r32(c, r1+12) < (int32_t)mem_r32(c, r2+12) ? (int32_t)mem_r32(c, r1+12) : (int32_t)mem_r32(c, r2+12);
                if (l < r && t < b) {
                    mem_w32(c, dst, (uint32_t)l); mem_w32(c, dst+4, (uint32_t)t);
                    mem_w32(c, dst+8, (uint32_t)r); mem_w32(c, dst+12, (uint32_t)b);
                    stdcall_ret(c, 3, 1u); return;
                }
                memset(c->mem + dst, 0, 16);
            }
            stdcall_ret(c, 3, 0u); return;
        }
        if (strcmp(sym, "GetParent") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "GetWindow") == 0) { stdcall_ret(c, 2, 0u); return; }
        if (strcmp(sym, "GetClassNameA") == 0) {
            uint32_t buf = arg(c, 2), mx = arg(c, 3);
            if (buf && mx > 0) c->mem[buf] = 0;
            stdcall_ret(c, 3, 0u); return;
        }
        if (strcmp(sym, "EnumChildWindows") == 0) { stdcall_ret(c, 3, 1u); return; }
        if (strcmp(sym, "IsDialogMessageA") == 0) { stdcall_ret(c, 2, 0u); return; }
        if (strcmp(sym, "GetDlgItem") == 0) { stdcall_ret(c, 2, 0u); return; }
        if (strcmp(sym, "GetDlgCtrlID") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "IsWindowVisible") == 0 || strcmp(sym, "IsWindowEnabled") == 0) { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "EnableWindow") == 0) { stdcall_ret(c, 2, 0u); return; }
        if (strcmp(sym, "ChildWindowFromPointEx") == 0) { stdcall_ret(c, 4, 0u); return; }
        if (strcmp(sym, "CallWindowProcA") == 0) { stdcall_ret(c, 5, 0u); return; }
        if (strcmp(sym, "DefWindowProcA") == 0) { stdcall_ret(c, 4, (arg(c, 2) == 0x0081u) ? 1u : 0u); return; }
        if (strcmp(sym, "GetWindowLongA") == 0) { stdcall_ret(c, 2, 0u); return; }
        if (strcmp(sym, "SetWindowLongA") == 0) { stdcall_ret(c, 3, 0u); return; }
        if (strcmp(sym, "GetAsyncKeyState") == 0) {
            stdcall_ret(c, 1, (uint32_t)(uint16_t)ra2_input_get_async_key_state((uint8_t)arg(c, 1)));
            return;
        }
        if (strcmp(sym, "GetKeyState") == 0) {
            stdcall_ret(c, 1, (uint32_t)(uint16_t)ra2_input_get_key_state((uint8_t)arg(c, 1)));
            return;
        }
        if (strcmp(sym, "MapVirtualKeyA") == 0) {
            stdcall_ret(c, 2, kbd_map_virtual_key(arg(c, 1), arg(c, 2)));
            return;
        }
        if (strcmp(sym, "ToAscii") == 0) {
            uint32_t vk = arg(c, 1), sc = arg(c, 2), st = arg(c, 3), out = arg(c, 4);
            int ch = -1;
            if (st && out && vk <= 0xffu && !(sc & 0x8000u)) {
                int shift = (mem_r8(c, st + 0x10u) & 0x80u) != 0;
                int ctrl  = (mem_r8(c, st + 0x11u) & 0x80u) != 0;
                int alt   = (mem_r8(c, st + 0x12u) & 0x80u) != 0;
                int caps  = (mem_r8(c, st + 0x14u) & 0x01u) != 0;
                if (!(ctrl && alt)) ch = kbd_vk_to_char(vk, shift, ctrl, caps);
            }
            if (ch >= 0) mem_w16(c, out, (uint16_t)ch);
            stdcall_ret(c, 5, ch >= 0 ? 1u : 0u);
            return;
        }
        if (strcmp(sym, "GetKeyNameTextA") == 0) {
            uint32_t lp = arg(c, 1), buf = arg(c, 2);
            int32_t size = (int32_t)arg(c, 3);
            uint32_t len = 0;
            if (buf) {
                char one[2];
                const char *name = kbd_key_name(lp, one);
                if (size > 0) {
                    len = (uint32_t)strlen(name);
                    if (len > (uint32_t)size - 1u) len = (uint32_t)size - 1u;
                    memcpy(c->mem + buf, name, len);
                }
                mem_w8(c, buf + len, 0);
            }
            stdcall_ret(c, 3, len);
            return;
        }
        if (strcmp(sym, "MessageBoxA") == 0) {
            uint32_t txt = arg(c, 2), cap = arg(c, 3);
            fprintf(stderr, "[MessageBoxA] %s: %s\n",
                    cap ? (const char *)(c->mem + cap) : "",
                    txt ? (const char *)(c->mem + txt) : "");
            stdcall_ret(c, 4, 1u); /* IDOK */
            return;
        }
        if (strcmp(sym, "wsprintfA") == 0) {
            /* cdecl varargs: wsprintfA(dst, fmt, ...) */
            uint32_t dst_va = arg(c, 1), fmt_va = arg(c, 2);
            const char *f = fmt_va ? (const char *)(c->mem + fmt_va) : "";
            char out[2048];
            size_t opos = 0;
            int argi = 3;
            while (*f && opos + 1 < sizeof(out)) {
                if (*f != '%') { out[opos++] = *f++; continue; }
                const char *spec_start = f++;
                if (*f == '%') { out[opos++] = '%'; f++; continue; }
                /* flags */
                while (*f == '-' || *f == '+' || *f == ' ' || *f == '#' || *f == '0') f++;
                /* width */
                while (*f >= '0' && *f <= '9') f++;
                /* precision */
                if (*f == '.') { f++; while (*f >= '0' && *f <= '9') f++; }
                /* length */
                if (*f == 'l' || *f == 'h') f++;
                char conv = *f;
                if (!conv) break;
                f++;
                char spec[32];
                size_t slen = (size_t)(f - spec_start);
                if (slen >= sizeof(spec)) slen = sizeof(spec) - 1;
                memcpy(spec, spec_start, slen);
                spec[slen] = '\0';
                uint32_t v = arg(c, argi++);
                char piece[512];
                int pn = 0;
                if (conv == 's' || conv == 'S') {
                    const char *s = v ? (const char *)(c->mem + v) : "(null)";
                    pn = snprintf(piece, sizeof(piece), spec, s);
                } else if (conv == 'c' || conv == 'C') {
                    pn = snprintf(piece, sizeof(piece), spec, (int)(v & 0xFFu));
                } else if (conv == 'd' || conv == 'i') {
                    pn = snprintf(piece, sizeof(piece), spec, (int32_t)v);
                } else if (conv == 'u' || conv == 'x' || conv == 'X' || conv == 'o') {
                    pn = snprintf(piece, sizeof(piece), spec, (uint32_t)v);
                } else if (conv == 'p') {
                    pn = snprintf(piece, sizeof(piece), "0x%08x", v);
                } else {
                    pn = snprintf(piece, sizeof(piece), "%s", spec);
                }
                if (pn > 0) {
                    if (opos + (size_t)pn >= sizeof(out)) pn = (int)(sizeof(out) - 1 - opos);
                    memcpy(out + opos, piece, (size_t)pn);
                    opos += (size_t)pn;
                }
            }
            out[opos] = '\0';
            if (dst_va) memcpy(c->mem + dst_va, out, opos + 1);
            cdecl_ret(c, (uint32_t)opos);
            return;
        }
    }

    /* ======================== WINMM ======================== */
    if (strcasecmp(dll, "WINMM.dll") == 0) {
        if (strcmp(sym, "timeGetTime") == 0) {
            stdcall_ret(c, 0, ra2_hal_time_ms());
            return;
        }
        if (strcmp(sym, "timeBeginPeriod") == 0 || strcmp(sym, "timeEndPeriod") == 0) {
            stdcall_ret(c, 1, 0u); return;
        }
    }

    /* ======================== ADVAPI32 ======================== */
    if (strcasecmp(dll, "ADVAPI32.dll") == 0) {
        if (strcmp(sym, "RegOpenKeyExA") == 0) { stdcall_ret(c, 5, 2u); return; } /* ERROR_FILE_NOT_FOUND */
        if (strcmp(sym, "RegCreateKeyExA") == 0) {
            uint32_t phk = arg(c, 8);
            if (phk) mem_w32(c, phk, 0x00070001u);
            stdcall_ret(c, 9, 0u);
            return;
        }
        if (strcmp(sym, "RegQueryValueExA") == 0) { stdcall_ret(c, 6, 2u); return; }
        if (strcmp(sym, "RegSetValueExA") == 0) { stdcall_ret(c, 6, 0u); return; }
        if (strcmp(sym, "RegCloseKey") == 0) { stdcall_ret(c, 1, 0u); return; }
    }

    /* ======================== OLE32 / COMCTL32 / IMM32 / GDI32 / WSOCK32 ======================== */
    if (strcasecmp(dll, "ole32.dll") == 0) {
        if (strcmp(sym, "OleInitialize") == 0 || strcmp(sym, "CoInitialize") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "OleUninitialize") == 0 || strcmp(sym, "CoUninitialize") == 0) { stdcall_ret(c, 0, 0u); return; }
        if (strcmp(sym, "OleRun") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "CoDisconnectObject") == 0) { stdcall_ret(c, 2, 0u); return; }
        if (strcmp(sym, "CoRevokeClassObject") == 0) {
            uint32_t cookie = arg(c, 1);
            if (cookie >= 1u && cookie <= g_com_reg_count) g_com_classes[cookie - 1u].used = 0;
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "CoCreateInstance") == 0) {
            uint32_t clsid_va = arg(c, 1), outer_va = arg(c, 2), riid_va = arg(c, 4), ppv = arg(c, 5);
            static const uint8_t clsid_bf[16] = {
                0x10,0xad,0x40,0x14, 0xa8,0x6a, 0xd1,0x11, 0xb6,0xf9, 0x00,0xa0,0x24,0xdd,0xaf,0xd1
            };
            if (clsid_va && memcmp(c->mem + clsid_va, clsid_bf, 16) == 0) {
                uint32_t obj = com_create_blowfish(c);
                if (ppv) mem_w32(c, ppv, obj);
                stdcall_ret(c, 5, obj ? 0u : 0x8007000Eu);
                return;
            }
            if (clsid_va) {
                for (uint32_t i = 0; i < g_com_reg_count; i++) {
                    if (g_com_classes[i].used && memcmp(c->mem + clsid_va, g_com_classes[i].clsid, 16) == 0) {
                        uint32_t fac = g_com_classes[i].factory_va;
                        uint32_t vtbl = mem_r32(c, fac);
                        uint32_t create_fn = mem_r32(c, vtbl + 0x0Cu); /* IClassFactory::CreateInstance */
                        /* Pop CoCreateInstance's return address and 5 args first, then call factory->CreateInstance */
                        uint32_t saved_ret = pop32(c);
                        c->esp += 5u * 4u;
                        uint32_t saved_ebx = c->ebx, saved_esi = c->esi, saved_edi = c->edi, saved_ebp = c->ebp;
                        push32(c, ppv);
                        push32(c, riid_va);
                        push32(c, outer_va);
                        push32(c, fac);
                        push32(c, 0xDEADBEE0u);
                        ra2_dispatch_call(c, create_fn);
                        uint32_t hr = c->eax;
                        c->ebx = saved_ebx; c->esi = saved_esi; c->edi = saved_edi; c->ebp = saved_ebp;
                        c->eax = hr;
                        c->eip = saved_ret;
                        return;
                    }
                }
            }
            stdcall_ret(c, 5, 0x80040154u); /* REGDB_E_CLASSNOTREG */
            return;
        }
        if (strcmp(sym, "CoRegisterClassObject") == 0) {
            uint32_t clsid_va = arg(c, 1), punk_va = arg(c, 2), preg = arg(c, 5);
            uint32_t cookie = 0;
            if (clsid_va && punk_va && g_com_reg_count < MAX_COM_CLASSES) {
                uint32_t idx = g_com_reg_count++;
                g_com_classes[idx].used = 1;
                memcpy(g_com_classes[idx].clsid, c->mem + clsid_va, 16);
                g_com_classes[idx].factory_va = punk_va;
                cookie = idx + 1u;
            }
            if (preg) mem_w32(c, preg, cookie ? cookie : 1u);
            stdcall_ret(c, 5, 0u);
            return;
        }
        if (strcmp(sym, "CLSIDFromString") == 0) {
            uint32_t str_va = arg(c, 1), out_va = arg(c, 2);
            if (!str_va || !out_va) { stdcall_ret(c, 2, 0x80070057u); return; }
            uint8_t guid[16];
            if (parse_guid_utf16(c->mem + str_va, guid) == 0) {
                memcpy(c->mem + out_va, guid, 16);
                stdcall_ret(c, 2, 0u);
            } else {
                memset(c->mem + out_va, 0, 16);
                stdcall_ret(c, 2, 0x800401F3u /* CO_E_CLASSSTRING */);
            }
            return;
        }
        if (strcmp(sym, "StringFromGUID2") == 0) {
            uint32_t buf = arg(c, 2), maxc = arg(c, 3);
            const char *g = "{00000000-0000-0000-0000-000000000000}";
            uint32_t n = (uint32_t)strlen(g) + 1;
            if (buf && maxc >= n) {
                for (uint32_t i = 0; i < n; i++) mem_w16(c, buf + i * 2, (uint8_t)g[i]);
            }
            stdcall_ret(c, 3, n); return;
        }
    }
    if (strcasecmp(dll, "OLEAUT32.dll") == 0) {
        if (strcmp(sym, "ord#161") == 0 || strcmp(sym, "LoadTypeLib") == 0) {
            uint32_t pptlib = arg(c, 2);
            if (pptlib) mem_w32(c, pptlib, 0u);
            stdcall_ret(c, 2, 0x80004005u); /* E_FAIL (no typelib needed) */
            return;
        }
        if (strcmp(sym, "ord#33") == 0 || strcmp(sym, "RegisterTypeLib") == 0) { stdcall_ret(c, 3, 0u); return; }
        if (strcmp(sym, "ord#34") == 0 || strcmp(sym, "RevokeActiveObject") == 0) { stdcall_ret(c, 2, 0u); return; }
        if (strcmp(sym, "ord#6") == 0 || strcmp(sym, "SysFreeString") == 0) { stdcall_ret(c, 1, 0u); return; }
    }
    if (strcasecmp(dll, "EDRAW.dll") == 0 || strcasecmp(dll, "DDRAW.dll") == 0) {
        if (strcmp(sym, "DirectDrawCreate") == 0 || strcmp(sym, "ord#1") == 0) {
            uint32_t ppdd = arg(c, 2);
            uint32_t dd = com_create_directdraw(c);
            if (ppdd) mem_w32(c, ppdd, dd);
            RA2_LOG(RA2_LOG_COM, "[Win32] EDRAW!DirectDrawCreate() = 0x%08x\n", dd);
            stdcall_ret(c, 3, dd ? 0u : 0x8007000Eu);
            return;
        }
    }
    if (strcasecmp(dll, "DSOUND.dll") == 0) {
        if (strcmp(sym, "DirectSoundCreate") == 0 || strcmp(sym, "ord#1") == 0) {
            uint32_t ppds = arg(c, 2);
            uint32_t ds = com_create_directsound(c);
            if (ppds) mem_w32(c, ppds, ds);
            RA2_LOG(RA2_LOG_COM, "[Win32] DSOUND!DirectSoundCreate() = 0x%08x\n", ds);
            stdcall_ret(c, 3, ds ? 0u : 0x8007000Eu);
            return;
        }
    }
    if (strcasecmp(dll, "COMCTL32.dll") == 0) {
        if (strcmp(sym, "ord#17") == 0 || strcmp(sym, "InitCommonControls") == 0) { stdcall_ret(c, 0, 0u); return; }
    }
    if (strcasecmp(dll, "IMM32.dll") == 0) {
        if (strcmp(sym, "ImmGetContext") == 0) { stdcall_ret(c, 1, 0u); return; }
        if (strcmp(sym, "ImmAssociateContext") == 0) { stdcall_ret(c, 2, 0u); return; }
        if (strcmp(sym, "ImmNotifyIME") == 0) { stdcall_ret(c, 4, 1u); return; }
    }
    if (strcasecmp(dll, "GDI32.dll") == 0) {
        static uint32_t g_gdi_bkcolor = 0u, g_gdi_bkmode = 1u, g_gdi_textcolor = 0x00FFFFFFu;
        if (strcmp(sym, "GetStockObject") == 0) { stdcall_ret(c, 1, 0x00080001u); return; }
        if (strcmp(sym, "SelectObject") == 0)   { stdcall_ret(c, 2, 0x00080001u); return; }
        if (strcmp(sym, "SetBkColor") == 0)     { uint32_t prev = g_gdi_bkcolor;   g_gdi_bkcolor   = arg(c, 2); stdcall_ret(c, 2, prev); return; }
        if (strcmp(sym, "GetBkColor") == 0)     { stdcall_ret(c, 1, g_gdi_bkcolor); return; }
        if (strcmp(sym, "SetBkMode") == 0)      { uint32_t prev = g_gdi_bkmode;    g_gdi_bkmode    = arg(c, 2); stdcall_ret(c, 2, prev); return; }
        if (strcmp(sym, "GetBkMode") == 0)      { stdcall_ret(c, 1, g_gdi_bkmode); return; }
        if (strcmp(sym, "SetTextColor") == 0)   { uint32_t prev = g_gdi_textcolor; g_gdi_textcolor = arg(c, 2); stdcall_ret(c, 2, prev); return; }
        if (strcmp(sym, "GetTextColor") == 0)   { stdcall_ret(c, 1, g_gdi_textcolor); return; }
        if (strcmp(sym, "CreateSolidBrush") == 0) {
            static uint32_t g_gdi_brush_seq = 0x00080010u;
            stdcall_ret(c, 1, g_gdi_brush_seq++);
            return;
        }
        if (strcmp(sym, "DeleteObject") == 0)   { stdcall_ret(c, 1, 1u); return; }
        if (strcmp(sym, "GetTextMetricsA") == 0) {
            uint32_t tm_va = arg(c, 2);
            if (tm_va) {
                memset(c->mem + tm_va, 0, 56);
                mem_w32(c, tm_va + 0u,  16u); /* tmHeight */
                mem_w32(c, tm_va + 4u,  13u); /* tmAscent */
                mem_w32(c, tm_va + 8u,   3u); /* tmDescent */
                mem_w32(c, tm_va + 20u,  8u); /* tmAveCharWidth */
                mem_w32(c, tm_va + 24u, 16u); /* tmMaxCharWidth */
                mem_w32(c, tm_va + 28u, 400u); /* tmWeight */
            }
            stdcall_ret(c, 2, 1u);
            return;
        }
    }
    if (strcasecmp(dll, "WSOCK32.dll") == 0 || strcasecmp(dll, "WS2_32.dll") == 0) {
        if (strcmp(sym, "ord#115") == 0 || strcmp(sym, "WSAStartup") == 0) {
            uint32_t ver = arg(c, 1), data_va = arg(c, 2);
            if (data_va) {
                memset(c->mem + data_va, 0, 400);
                mem_w16(c, data_va + 0u, (uint16_t)(ver ? ver : 0x0101u));
                mem_w16(c, data_va + 2u, 0x0202u);
                strcpy((char *)(c->mem + data_va + 4u), "RA2 iPad POSIX Winsock 1.1");
                strcpy((char *)(c->mem + data_va + 261u), "Running");
                mem_w16(c, data_va + 390u, 64u);
                mem_w16(c, data_va + 392u, 65467u);
            }
            g_wsa_last_error = 0;
            stdcall_ret(c, 2, 0u);
            return;
        }
        if (strcmp(sym, "ord#116") == 0 || strcmp(sym, "WSACleanup") == 0) {
            g_wsa_last_error = 0;
            stdcall_ret(c, 0, 0u);
            return;
        }
        if (strcmp(sym, "ord#111") == 0 || strcmp(sym, "WSAGetLastError") == 0) {
            stdcall_ret(c, 0, g_wsa_last_error);
            return;
        }
        if (strcmp(sym, "ord#1111") == 0 || strcmp(sym, "EnumProtocolsA") == 0) {
            stdcall_ret(c, 3, 0u);
            return;
        }
        if (strcmp(sym, "ord#8") == 0 || strcmp(sym, "htonl") == 0 || strcmp(sym, "ord#14") == 0 || strcmp(sym, "ntohl") == 0) {
            stdcall_ret(c, 1, __builtin_bswap32(arg(c, 1)));
            return;
        }
        if (strcmp(sym, "ord#9") == 0 || strcmp(sym, "htons") == 0 || strcmp(sym, "ord#15") == 0 || strcmp(sym, "ntohs") == 0) {
            uint16_t v = (uint16_t)arg(c, 1);
            stdcall_ret(c, 1, (uint32_t)((v >> 8) | ((v & 0xFFu) << 8)));
            return;
        }
        if (strcmp(sym, "ord#10") == 0 || strcmp(sym, "inet_addr") == 0) {
            uint32_t ip_va = arg(c, 1);
            const char *ip = (ip_va >= 0x10000u) ? (const char *)(c->mem + ip_va) : "";
            in_addr_t a = inet_addr(ip);
            RA2_LOG(RA2_LOG_WSOCK, "[WSOCK] inet_addr('%s') -> 0x%08x\n", ip, (uint32_t)a);
            stdcall_ret(c, 1, (uint32_t)a);
            return;
        }
        if (strcmp(sym, "ord#11") == 0 || strcmp(sym, "inet_ntoa") == 0) {
            struct in_addr in;
            uint32_t v = arg(c, 1);
            memcpy(&in.s_addr, &v, 4);
            const char *s = inet_ntoa(in);
            uint32_t va = g_wsock_scratch_va;
            strcpy((char *)(c->mem + va), s ? s : "0.0.0.0");
            stdcall_ret(c, 1, va);
            return;
        }
        if (strcmp(sym, "ord#23") == 0 || strcmp(sym, "socket") == 0) {
            int af = (int)arg(c, 1), type = (int)arg(c, 2), proto = (int)arg(c, 3);
            int p_af = (af == 2) ? AF_INET : AF_INET;
            int p_type = (type == 1) ? SOCK_STREAM : SOCK_DGRAM;
            int p_proto = (proto == 6) ? IPPROTO_TCP : (proto == 17 ? IPPROTO_UDP : 0);
            int fd = socket(p_af, p_type, p_proto);
            if (fd < 0) {
                g_wsa_last_error = errno_to_wsa(errno);
                stdcall_ret(c, 3, WIN_INVALID_SOCKET);
                return;
            }
            int one = 1;
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
            int slot = -1;
            for (int i = 0; i < MAX_WSOCKS; i++) {
                if (!g_wsocks[i].used) { slot = i; break; }
            }
            if (slot < 0) {
                close(fd);
                g_wsa_last_error = 10024u;
                stdcall_ret(c, 3, WIN_INVALID_SOCKET);
                return;
            }
            memset(&g_wsocks[slot], 0, sizeof(g_wsocks[slot]));
            g_wsocks[slot].used = 1;
            g_wsocks[slot].fd = fd;
            uint32_t h = WSOCK_HANDLE_BASE + (uint32_t)slot;
            RA2_LOG(RA2_LOG_WSOCK, "[WSOCK] socket(af=%d, type=%d, proto=%d) -> h=0x%x (fd=%d)\n", af, type, proto, h, fd);
            g_wsa_last_error = 0;
            stdcall_ret(c, 3, h);
            return;
        }
        if (strcmp(sym, "ord#2") == 0 || strcmp(sym, "bind") == 0) {
            wsock_slot_t *s = wsock_get(arg(c, 1));
            uint32_t addr_va = arg(c, 2);
            if (!s || !addr_va) { g_wsa_last_error = 10038u; stdcall_ret(c, 3, WIN_SOCKET_ERROR); return; }
            struct sockaddr_in sa;
            wsock_read_sockaddr(c, addr_va, &sa);
            int rc = bind(s->fd, (struct sockaddr *)&sa, sizeof(sa));
            if (rc < 0) {
                g_wsa_last_error = errno_to_wsa(errno);
                RA2_LOG(RA2_LOG_WSOCK, "[WSOCK] bind(h=0x%x, port=%u) FAILED errno=%d\n", arg(c, 1), ntohs(sa.sin_port), errno);
                stdcall_ret(c, 3, WIN_SOCKET_ERROR);
                return;
            }
            RA2_LOG(RA2_LOG_WSOCK, "[WSOCK] bind(h=0x%x, ip=%s, port=%u) OK\n", arg(c, 1), inet_ntoa(sa.sin_addr), ntohs(sa.sin_port));
            g_wsa_last_error = 0;
            stdcall_ret(c, 3, 0u);
            return;
        }
        if (strcmp(sym, "ord#3") == 0 || strcmp(sym, "closesocket") == 0) {
            wsock_slot_t *s = wsock_get(arg(c, 1));
            if (!s) { g_wsa_last_error = 10038u; stdcall_ret(c, 1, WIN_SOCKET_ERROR); return; }
            close(s->fd);
            s->used = 0;
            g_wsa_last_error = 0;
            stdcall_ret(c, 1, 0u);
            return;
        }
        if (strcmp(sym, "ord#6") == 0 || strcmp(sym, "getsockname") == 0) {
            wsock_slot_t *s = wsock_get(arg(c, 1));
            uint32_t name_va = arg(c, 2), namelen_va = arg(c, 3);
            if (!s || !name_va || !namelen_va) { g_wsa_last_error = 10038u; stdcall_ret(c, 3, WIN_SOCKET_ERROR); return; }
            struct sockaddr_in sa;
            socklen_t slen = sizeof(sa);
            if (getsockname(s->fd, (struct sockaddr *)&sa, &slen) < 0) {
                g_wsa_last_error = errno_to_wsa(errno);
                stdcall_ret(c, 3, WIN_SOCKET_ERROR);
                return;
            }
            wsock_write_sockaddr(c, name_va, &sa);
            mem_w32(c, namelen_va, 16u);
            g_wsa_last_error = 0;
            stdcall_ret(c, 3, 0u);
            return;
        }
        if (strcmp(sym, "ord#12") == 0 || strcmp(sym, "ioctlsocket") == 0) {
            wsock_slot_t *s = wsock_get(arg(c, 1));
            uint32_t cmd = arg(c, 2), argp_va = arg(c, 3);
            if (!s || !argp_va) { g_wsa_last_error = 10038u; stdcall_ret(c, 3, WIN_SOCKET_ERROR); return; }
            if (cmd == 0x8004667Eu /* FIONBIO */) {
                uint32_t nb = mem_r32(c, argp_va);
                int fl = fcntl(s->fd, F_GETFL, 0);
                fcntl(s->fd, F_SETFL, nb ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK));
                s->nonblock = nb ? 1 : 0;
                g_wsa_last_error = 0;
                stdcall_ret(c, 3, 0u);
                return;
            }
            if (cmd == 0x4004667Fu /* FIONREAD */) {
                int avail = 0;
                ioctl(s->fd, FIONREAD, &avail);
                mem_w32(c, argp_va, (uint32_t)avail);
                g_wsa_last_error = 0;
                stdcall_ret(c, 3, 0u);
                return;
            }
            g_wsa_last_error = 0;
            stdcall_ret(c, 3, 0u);
            return;
        }
        if (strcmp(sym, "ord#101") == 0 || strcmp(sym, "WSAAsyncSelect") == 0) {
            wsock_slot_t *s = wsock_get(arg(c, 1));
            uint32_t hwnd = arg(c, 2), wmsg = arg(c, 3), lev = arg(c, 4);
            if (!s) { g_wsa_last_error = 10038u; stdcall_ret(c, 4, WIN_SOCKET_ERROR); return; }
            s->async_hwnd = hwnd;
            s->async_msg = (lev != 0) ? wmsg : 0u;
            s->async_events = lev;
            s->read_armed = 1;
            s->write_armed = 1;
            int fl = fcntl(s->fd, F_GETFL, 0);
            if (lev != 0) {
                fcntl(s->fd, F_SETFL, fl | O_NONBLOCK);
                s->nonblock = 1;
            } else {
                fcntl(s->fd, F_SETFL, fl & ~O_NONBLOCK);
                s->nonblock = 0;
            }
            RA2_LOG(RA2_LOG_WSOCK, "[WSOCK] WSAAsyncSelect(h=0x%x, hwnd=0x%x, msg=0x%x, ev=0x%x) -> 0\n",
                    arg(c, 1), hwnd, wmsg, lev);
            g_wsa_last_error = 0;
            stdcall_ret(c, 4, 0u);
            return;
        }
        if (strcmp(sym, "ord#21") == 0 || strcmp(sym, "setsockopt") == 0) {
            wsock_slot_t *s = wsock_get(arg(c, 1));
            uint32_t level = arg(c, 2), optname = arg(c, 3), optval_va = arg(c, 4), optlen = arg(c, 5);
            if (!s) { g_wsa_last_error = 10038u; stdcall_ret(c, 5, WIN_SOCKET_ERROR); return; }
            int p_level = (level == 0xFFFFu) ? SOL_SOCKET : (int)level;
            int p_opt = -1;
            if (level == 0xFFFFu) {
                if (optname == 0x0004u) p_opt = SO_REUSEADDR;
                else if (optname == 0x0020u) p_opt = SO_BROADCAST;
                else if (optname == 0x1001u) p_opt = SO_SNDBUF;
                else if (optname == 0x1002u) p_opt = SO_RCVBUF;
            }
            if (p_opt >= 0 && optval_va && optlen >= 4) {
                int val = (int)mem_r32(c, optval_va);
                setsockopt(s->fd, p_level, p_opt, &val, sizeof(val));
            }
            g_wsa_last_error = 0;
            stdcall_ret(c, 5, 0u);
            return;
        }
        if (strcmp(sym, "ord#7") == 0 || strcmp(sym, "getsockopt") == 0) {
            wsock_slot_t *s = wsock_get(arg(c, 1));
            uint32_t level = arg(c, 2), optname = arg(c, 3), optval_va = arg(c, 4), optlen_va = arg(c, 5);
            if (!s) { g_wsa_last_error = 10038u; stdcall_ret(c, 5, WIN_SOCKET_ERROR); return; }
            int val = 0;
            if (level == 0xFFFFu && optname == 0x1001u) val = 65536;
            else if (level == 0xFFFFu && optname == 0x1002u) val = 65536;
            else if (level == 0xFFFFu && optname == 0x2003u) val = 65507;
            if (optval_va) mem_w32(c, optval_va, (uint32_t)val);
            if (optlen_va) mem_w32(c, optlen_va, 4u);
            g_wsa_last_error = 0;
            stdcall_ret(c, 5, 0u);
            return;
        }
        if (strcmp(sym, "ord#19") == 0 || strcmp(sym, "send") == 0 ||
            strcmp(sym, "ord#20") == 0 || strcmp(sym, "sendto") == 0) {
            int is_send = (strcmp(sym, "ord#19") == 0 || strcmp(sym, "send") == 0);
            wsock_slot_t *s = wsock_get(arg(c, 1));
            uint32_t buf_va = arg(c, 2), len = arg(c, 3), to_va = arg(c, 5);
            if (!s || !buf_va) { g_wsa_last_error = 10038u; stdcall_ret(c, is_send ? 4 : 6, WIN_SOCKET_ERROR); return; }
            struct sockaddr_in sa;
            ssize_t n;
            if (to_va && !is_send) {
                wsock_read_sockaddr(c, to_va, &sa);
                n = sendto(s->fd, c->mem + buf_va, len, MSG_DONTWAIT, (struct sockaddr *)&sa, sizeof(sa));
            } else {
                n = send(s->fd, c->mem + buf_va, len, MSG_DONTWAIT);
            }
            if (n < 0) {
                g_wsa_last_error = errno_to_wsa(errno);
                if (g_wsa_last_error == 10035u) s->write_armed = 1; /* re-arm FD_WRITE */
                stdcall_ret(c, is_send ? 4 : 6, WIN_SOCKET_ERROR);
                return;
            }
            g_wsock_sendto_cnt++;
            g_wsa_last_error = 0;
            stdcall_ret(c, is_send ? 4 : 6, (uint32_t)n);
            return;
        }
        if (strcmp(sym, "ord#16") == 0 || strcmp(sym, "recv") == 0 ||
            strcmp(sym, "ord#17") == 0 || strcmp(sym, "recvfrom") == 0) {
            int is_recv = (strcmp(sym, "ord#16") == 0 || strcmp(sym, "recv") == 0);
            wsock_slot_t *s = wsock_get(arg(c, 1));
            uint32_t buf_va = arg(c, 2), len = arg(c, 3), from_va = arg(c, 5), fromlen_va = arg(c, 6);
            if (!s || !buf_va) { g_wsa_last_error = 10038u; stdcall_ret(c, is_recv ? 4 : 6, WIN_SOCKET_ERROR); return; }
            struct sockaddr_in sa;
            socklen_t slen = sizeof(sa);
            ssize_t n = recvfrom(s->fd, c->mem + buf_va, len, MSG_DONTWAIT, (struct sockaddr *)&sa, &slen);
            s->read_armed = 1; /* recv/recvfrom re-enables FD_READ notification */
            if (n < 0) {
                g_wsa_last_error = errno_to_wsa(errno);
                stdcall_ret(c, is_recv ? 4 : 6, WIN_SOCKET_ERROR);
                return;
            }
            if (!is_recv && from_va) wsock_write_sockaddr(c, from_va, &sa);
            if (!is_recv && fromlen_va) mem_w32(c, fromlen_va, 16u);
            g_wsock_recvfrom_cnt++;
            g_wsa_last_error = 0;
            stdcall_ret(c, is_recv ? 4 : 6, (uint32_t)n);
            return;
        }
        if (strcmp(sym, "ord#18") == 0 || strcmp(sym, "select") == 0) {
            uint32_t rfds_va = arg(c, 2), wfds_va = arg(c, 3), efds_va = arg(c, 4), tv_va = arg(c, 5);
            fd_set rf, wf;
            FD_ZERO(&rf); FD_ZERO(&wf);
            int maxfd = -1;
            uint32_t rcnt = rfds_va ? mem_r32(c, rfds_va) : 0;
            if (rcnt > 64) rcnt = 64;
            for (uint32_t i = 0; i < rcnt; i++) {
                wsock_slot_t *s = wsock_get(mem_r32(c, rfds_va + 4u + i * 4u));
                if (s) { FD_SET(s->fd, &rf); if (s->fd > maxfd) maxfd = s->fd; }
            }
            uint32_t wcnt = wfds_va ? mem_r32(c, wfds_va) : 0;
            if (wcnt > 64) wcnt = 64;
            for (uint32_t i = 0; i < wcnt; i++) {
                wsock_slot_t *s = wsock_get(mem_r32(c, wfds_va + 4u + i * 4u));
                if (s) { FD_SET(s->fd, &wf); if (s->fd > maxfd) maxfd = s->fd; }
            }
            struct timeval tv = {0, 0};
            if (tv_va) {
                tv.tv_sec  = (time_t)(int32_t)mem_r32(c, tv_va);
                tv.tv_usec = (suseconds_t)(int32_t)mem_r32(c, tv_va + 4u);
                if (tv.tv_sec > 0) tv.tv_sec = 0;
                if (tv.tv_usec > 5000) tv.tv_usec = 5000;
            }
            int rc = (maxfd >= 0) ? select(maxfd + 1, rfds_va ? &rf : NULL, wfds_va ? &wf : NULL, NULL, &tv) : 0;
            if (rc < 0) { g_wsa_last_error = errno_to_wsa(errno); stdcall_ret(c, 5, WIN_SOCKET_ERROR); return; }
            if (rfds_va) {
                uint32_t out = 0;
                for (uint32_t i = 0; i < rcnt; i++) {
                    uint32_t h = mem_r32(c, rfds_va + 4u + i * 4u);
                    wsock_slot_t *s = wsock_get(h);
                    if (s && FD_ISSET(s->fd, &rf)) mem_w32(c, rfds_va + 4u + (out++) * 4u, h);
                }
                mem_w32(c, rfds_va, out);
            }
            if (wfds_va) {
                uint32_t out = 0;
                for (uint32_t i = 0; i < wcnt; i++) {
                    uint32_t h = mem_r32(c, wfds_va + 4u + i * 4u);
                    wsock_slot_t *s = wsock_get(h);
                    if (s && FD_ISSET(s->fd, &wf)) mem_w32(c, wfds_va + 4u + (out++) * 4u, h);
                }
                mem_w32(c, wfds_va, out);
            }
            if (efds_va) mem_w32(c, efds_va, 0u);
            g_wsa_last_error = 0;
            stdcall_ret(c, 5, (uint32_t)rc);
            return;
        }
        if (strcmp(sym, "ord#57") == 0 || strcmp(sym, "gethostname") == 0) {
            uint32_t name_va = arg(c, 1), namelen = arg(c, 2);
            if (name_va && namelen > 0) snprintf((char *)(c->mem + name_va), namelen, "ra2-ipad");
            g_wsa_last_error = 0;
            stdcall_ret(c, 2, 0u);
            return;
        }
        if (strcmp(sym, "ord#52") == 0 || strcmp(sym, "gethostbyname") == 0) {
            uint32_t base = g_wsock_scratch_va + 0x100u;
            uint32_t name_va = base + 0x40u;
            uint32_t aliases_va = base + 0x60u;
            uint32_t addr_list_va = base + 0x70u;
            uint32_t addr_va = base + 0x80u;
            strcpy((char *)(c->mem + name_va), "ra2-ipad");
            mem_w32(c, aliases_va, 0u);
            mem_w32(c, addr_va, htonl(0x7F000001u));
            mem_w32(c, addr_list_va + 0u, addr_va);
            mem_w32(c, addr_list_va + 4u, 0u);
            mem_w32(c, base + 0u, name_va);
            mem_w32(c, base + 4u, aliases_va);
            mem_w16(c, base + 8u, 2u);
            mem_w16(c, base + 10u, 4u);
            mem_w32(c, base + 12u, addr_list_va);
            g_wsa_last_error = 0;
            stdcall_ret(c, 1, base);
            return;
        }
    }

    /* Unimplemented IAT symbol: halt cleanly with diagnostics */
    fprintf(stderr, "[UNIMPLEMENTED IAT] %s!%s (ret=0x%08x, a1=0x%08x, a2=0x%08x, a3=0x%08x, a4=0x%08x)\n",
            dll, sym, mem_r32(c, c->esp), arg(c, 1), arg(c, 2), arg(c, 3), arg(c, 4));
    ra2_halt_fatal_error(c, 0xDEAD0004u, "unimplemented Win32 IAT");
}

void win32_call_iat_index(CPU *c, uint32_t idx) {
    if (idx >= ra2_iat_table_count) {
        ra2_halt_fatal_error(c, 0xDEAD0005u, "IAT index out of range");
        return;
    }
    win32_dispatch_named(c, ra2_iat_table[idx].dll, ra2_iat_table[idx].symbol);
}

void win32_call_iat_slot(CPU *c, uint32_t iat_slot_va) {
    /* Binary search sorted ra2_iat_table */
    size_t lo = 0, hi = ra2_iat_table_count;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (ra2_iat_table[mid].va == iat_slot_va) {
            win32_dispatch_named(c, ra2_iat_table[mid].dll, ra2_iat_table[mid].symbol);
            return;
        }
        if (ra2_iat_table[mid].va < iat_slot_va) lo = mid + 1;
        else hi = mid;
    }
    fprintf(stderr, "[UNKNOWN IAT SLOT] 0x%08x\n", iat_slot_va);
    ra2_halt_fatal_error(c, 0xDEAD0006u, "unknown IAT slot");
}

void win32_call_proc_stub(CPU *c, uint32_t stub_va) {
    uint32_t idx = (stub_va - 0x7E000000u) >> 2;
    if (idx >= g_proc_count) {
        ra2_halt_fatal_error(c, 0xDEAD0007u, "proc stub out of range");
        return;
    }
    win32_dispatch_named(c, g_procs[idx].dll, g_procs[idx].sym);
}


void win32_close_all_handles(void) {
    for (uint32_t i = 0; i < MAX_FILES; i++) {
        if (g_files[i].used) {
            close(g_files[i].fd);
            g_files[i].used = 0;
        }
    }
    for (uint32_t i = 0; i < MAX_FINDS; i++) {
        if (g_finds[i].used) {
            find_close_dirs(&g_finds[i]);
            g_finds[i].used = 0;
        }
    }
    for (uint32_t i = 0; i < MAX_WSOCKS; i++) {
        if (g_wsocks[i].used) {
            if (g_wsocks[i].fd >= 0) close(g_wsocks[i].fd);
            g_wsocks[i].used = 0;
            g_wsocks[i].fd = -1;
        }
    }
    memset(g_posted, 0, sizeof(g_posted));
    g_posted_head = 0;
    g_posted_count = 0;
    memset(g_com_classes, 0, sizeof(g_com_classes));
    g_com_reg_count = 0;
    memset(g_procs, 0, sizeof(g_procs));
    g_proc_count = 0;
    g_wndproc_va = 0;
    win32_dialog_reset();
}
