#define _GNU_SOURCE
#include "ra2_aot.h"
#include "ra2_aot_internal.h"
#include "cpu_state.h"
#include "ra2_log.h"
#include "guest_threads.h"
#include "mem.h"
#include "x87_fpu.h"
#include "win32_shim.h"
#include "com_hle.h"
#include "ra2_fs.h"
#include "ra2_hal.h"

#include <fcntl.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define RA2_AOT_DEFAULT_CMDLINE "gamemd-spawn.exe -SPAWN"
#define RA2_AOT_DEFAULT_EXE     "C:\\HTRA2Game\\gamemd-spawn.exe"

/* Host frame dump hooks (Linux thin shell only; NULL = disabled). */
const char *ra2_host_dump_frames_dir = NULL;
const char *ra2_host_dump_last_frame = NULL;
uint64_t ra2_host_frames_presented = 0;
uint64_t ra2_host_frames_nonblack = 0;
uint64_t ra2_host_last_nonblack_seq = 0;

static atomic_int g_stop_requested = 0;
static atomic_int g_stop_code = 0;
static atomic_int g_in_use = 0;
static int g_running = 0;
/* Main guest CPU while ra2_aot_run() is active; read by host signal handlers. */
CPU *ra2_aot_debug_cpu = NULL;

static ra2_video_present_cb g_host_present_cb = NULL;
static void *g_host_present_ud = NULL;

int ra2_aot_stop_requested(void) {
    return atomic_load_explicit(&g_stop_requested, memory_order_acquire);
}

int32_t ra2_aot_stop_code(void) {
    return (int32_t)atomic_load_explicit(&g_stop_code, memory_order_acquire);
}

void ra2_aot_request_stop_async(int32_t exit_code) {
    atomic_store_explicit(&g_stop_code, (int)exit_code, memory_order_release);
    atomic_store_explicit(&g_stop_requested, 1, memory_order_release);
}

void ra2_aot_request_stop(int32_t exit_code) {
    ra2_aot_request_stop_async(exit_code);
    ra2_input_post_quit(exit_code);
}

void ra2_aot_check_stop(void) {
    if (!g_running || !ra2_aot_stop_requested()) return;
    ra2_halt(NULL, (uint32_t)ra2_aot_stop_code(), "stop requested");
}

void ra2_aot_scheduler_exit(uint32_t code, int fatal, const char *reason) {
    if (fatal) ra2_halt_fatal_error(NULL, code, reason);
    ra2_halt(NULL, code, reason);
}

/* ---------------- frame dump helpers (host diagnostics) ---------------- */

static int write_bgra_ppm(const char *path, const uint8_t *bgra, uint32_t w, uint32_t h, uint32_t pitch) {
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    fprintf(f, "P6\n%u %u\n255\n", w, h);
    uint8_t *row = (uint8_t *)malloc((size_t)w * 3u);
    if (!row) { fclose(f); return -1; }
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *src = bgra + (size_t)y * pitch;
        for (uint32_t x = 0; x < w; x++) {
            row[x * 3 + 0] = src[x * 4 + 2];
            row[x * 3 + 1] = src[x * 4 + 1];
            row[x * 3 + 2] = src[x * 4 + 0];
        }
        fwrite(row, 1, (size_t)w * 3u, f);
    }
    free(row);
    fclose(f);
    return 0;
}

static int frame_is_nonblack(const ra2_frame_view_t *fv, uint64_t *out_nonblack_px, int need_exact_count) {
    uint64_t nb = 0;
    for (uint32_t y = 0; y < fv->height; y += 2) {
        const uint8_t *row = fv->bgra_pixels + (size_t)y * fv->pitch;
        for (uint32_t x = 0; x < fv->width; x += 2) {
            if ((row[x * 4 + 0] | row[x * 4 + 1] | row[x * 4 + 2]) != 0) {
                nb++;
                if (!need_exact_count && nb > 100u) {
                    if (out_nonblack_px) *out_nonblack_px = nb;
                    return 1;
                }
            }
        }
    }
    if (out_nonblack_px) *out_nonblack_px = nb;
    return nb > 100u;
}

/* Library present hook: frame accounting, dumping, then the host callback
 * registered before ra2_aot_run(). HAL holds the frame until this returns, so
 * neither this hook nor the host callback may yield or longjmp. Yielding and
 * stop checks happen in com_hle.c after ra2_video_present() returns. */
static void on_video_present(const ra2_frame_view_t *fv, void *user_data) {
    (void)user_data;
    ra2_host_frames_presented++;
    int log_this = (ra2_log_mask & RA2_LOG_VIDEO) &&
                   (ra2_host_frames_presented <= 10 || (ra2_host_frames_presented % 10 == 0));
    uint64_t nb = 0;
    int nonblack = (ra2_host_frames_nonblack > 0 && !log_this)
                 ? 1
                 : frame_is_nonblack(fv, &nb, log_this);
    if (nonblack) {
        ra2_host_frames_nonblack++;
        ra2_host_last_nonblack_seq = fv->frame_seq;
        if (ra2_host_dump_last_frame) {
            write_bgra_ppm(ra2_host_dump_last_frame, fv->bgra_pixels, fv->width, fv->height, fv->pitch);
        }
    }
    if (ra2_host_dump_frames_dir) {
        char p[512];
        snprintf(p, sizeof(p), "%s/frame_%04llu.ppm", ra2_host_dump_frames_dir, (unsigned long long)fv->frame_seq);
        write_bgra_ppm(p, fv->bgra_pixels, fv->width, fv->height, fv->pitch);
    }
    if ((ra2_log_mask & RA2_LOG_VIDEO) && (ra2_host_frames_presented <= 10 || (ra2_host_frames_presented % 10 == 0))) {
        fprintf(stderr, "[VIDEO] Present #%llu (%ux%u, nonblack_sample=%llu%s)\n",
                (unsigned long long)ra2_host_frames_presented, fv->width, fv->height,
                (unsigned long long)nb, nonblack ? " NON-BLACK" : " black");
    }
    if (g_host_present_cb) g_host_present_cb(fv, g_host_present_ud);
}

void ra2_host_dump_final_frame_if_needed(void) {
    if (!ra2_host_dump_last_frame || ra2_host_frames_nonblack > 0) return;
    ra2_frame_view_t fv;
    if (ra2_video_acquire_frame(&fv)) {
        write_bgra_ppm(ra2_host_dump_last_frame, fv.bgra_pixels, fv.width, fv.height, fv.pitch);
        ra2_video_release_frame();
    }
}

static int load_bin(uint8_t *arena, const char *path, uint32_t base_va) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) { perror(path); return -1; }
    struct stat st;
    if (fstat(fd, &st) < 0) { perror("fstat"); close(fd); return -1; }
    ssize_t off = 0;
    while (off < st.st_size) {
        ssize_t n = read(fd, arena + base_va + off, (size_t)(st.st_size - off));
        if (n <= 0) { perror("read"); close(fd); return -1; }
        off += n;
    }
    close(fd);
    RA2_LOG(RA2_LOG_STATS, "[LOADER] Mapped %s (%ld bytes) @ 0x%08x\n", path, (long)st.st_size, base_va);
    return 0;
}

int ra2_aot_run(const ra2_aot_config_t *cfg) {
    if (!cfg || cfg->struct_size != sizeof(ra2_aot_config_t) ||
        !cfg->game_dir || !cfg->game_dir[0] || !cfg->baked_dir || !cfg->baked_dir[0]) {
        return RA2_AOT_ERR_BAD_CONFIG;
    }
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(
            &g_in_use, &expected, 1, memory_order_acq_rel, memory_order_acquire)) {
        return RA2_AOT_ERR_ALREADY_RUN;
    }

    ra2_log_init();
    if (ra2_log_mask & RA2_LOG_IAT) ra2_trace_iat = 1;
    atomic_store_explicit(&g_stop_requested, 0, memory_order_release);
    atomic_store_explicit(&g_stop_code, 0, memory_order_release);
    {
        ra2_win32_msg_t stale_msg;
        while (ra2_input_pop_message(&stale_msg)) {}
    }
    ra2_host_frames_presented = ra2_host_frames_nonblack = ra2_host_last_nonblack_seq = 0;

    const char *cmdline = (cfg->command_line && cfg->command_line[0]) ? cfg->command_line : RA2_AOT_DEFAULT_CMDLINE;
    ra2_fs_set_dirs(cfg->game_dir, cfg->user_dir);
    if (ra2_fs_overlay_active()) mkdir(ra2_fs_user_dir(), 0755);

    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32,
                          PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE,
                          -1, 0);
    if (arena == MAP_FAILED) {
        perror("mmap 4GB arena");
        atomic_store_explicit(&g_in_use, 0, memory_order_release);
        return RA2_AOT_ERR_ARENA;
    }

    CPU cpu;
    memset(&cpu, 0, sizeof(cpu));
    cpu.mem = arena;
    ra2_aot_debug_cpu = &cpu;
    x87_init(&cpu);

    cpu.fs_base = 0x7FF00000u;
    mem_w32(&cpu, cpu.fs_base + 0x00u, 0xFFFFFFFFu);
    mem_w32(&cpu, cpu.fs_base + 0x04u, 0x00190000u);
    mem_w32(&cpu, cpu.fs_base + 0x08u, 0x00090000u);
    mem_w32(&cpu, cpu.fs_base + 0x18u, cpu.fs_base);
    mem_w32(&cpu, cpu.fs_base + 0x20u, 0x00001000u);
    mem_w32(&cpu, cpu.fs_base + 0x24u, 0x00001004u);
    mem_w32(&cpu, cpu.fs_base + 0x2Cu, 0x7FF01000u);
    mem_w32(&cpu, cpu.fs_base + 0x30u, 0x7FF10000u);
    mem_w32(&cpu, 0x7FF10000u + 0x08u, 0x00400000u);
    mem_w32(&cpu, 0x7FF10000u + 0x18u, 0x20000000u);

    cpu.esp = 0x0018FFF0u;
    push32(&cpu, 0xDEADBEEFu);

    /* Baked images must be mapped BEFORE IAT stubs / HLE state are written
     * into guest memory, otherwise load_bin() overwrites the IAT slots. */
    {
        char path_exe[1200], path_dll[1200];
        snprintf(path_exe, sizeof(path_exe), "%s/gamemd_baked.bin", cfg->baked_dir);
        snprintf(path_dll, sizeof(path_dll), "%s/htesport_baked.bin", cfg->baked_dir);
        if (load_bin(arena, path_exe, 0x00400000u) != 0 ||
            load_bin(arena, path_dll, 0x10000000u) != 0) {
            ra2_aot_debug_cpu = NULL;
            munmap(arena, (size_t)1ULL << 32);
            atomic_store_explicit(&g_in_use, 0, memory_order_release);
            return RA2_AOT_ERR_BAKED;
        }
    }

    /* Populate main-thread static TLS array (fs:[0x2c] = 0x7FF01000) from the
     * mapped PE .tls directory (HTEsport.dll _tls_index=0) before CRT init. */
    ra2_tls_init_thread_static(&cpu, cpu.fs_base);

    ra2_dispatch_init();
    ra2_iat_populate_memory(&cpu);

    if (cfg->video_width && cfg->video_height) {
        uint32_t cw = 0, ch = 0;
        ra2_pixel_format_t fmt = RA2_PIXFMT_RGB565;
        ra2_video_get_size(&cw, &ch, &fmt);
        ra2_video_set_mode(cfg->video_width, cfg->video_height, fmt);
    }

    /* Chain the host present callback instead of replacing it. */
    ra2_video_get_present_callback(&g_host_present_cb, &g_host_present_ud);
    ra2_video_set_present_callback(on_video_present, NULL);

    com_hle_init(&cpu);
    win32_init(&cpu, cmdline, RA2_AOT_DEFAULT_EXE);

    RA2_LOG(RA2_LOG_STATS, "[LOADER] Booting gamemd-spawn.exe @ 0x007cd80f (cmdline: %s)\n", cmdline);

    int rc;
    g_running = 1;
    ra2_halt_set_cpu(&cpu);
    ra2_halt_is_fatal = 0;
    ra2_halt_jmp_valid = 1;
    if (setjmp(ra2_halt_jmp) == 0) {
        if (ra2_dispatch_has(0x1003499fu) && ra2_dispatch_has(0x100340fbu)) {
            /* Initialize HTEsport.dll's MSVC/UCRT runtime and C++ static
             * constructors (.CRT$XIA..XIZ, .CRT$XCA..XCZ — including the
             * std::map sentinel at 0x10090670 used during match settlement)
             * without invoking HTEsport's user DllMain (0x1001e0e0), whose
             * .ttopoo hooks are already statically baked into gamemd_baked.bin. */
            push32(&cpu, 0xDEADBEEFu);
            ra2_dispatch_call(&cpu, 0x1003499fu); /* __security_init_cookie() */

            push32(&cpu, 0u);                     /* lpvReserved = NULL */
            push32(&cpu, 1u);                     /* fdwReason = DLL_PROCESS_ATTACH */
            push32(&cpu, 0x10000000u);            /* hinstDLL = HTEsport.dll */
            push32(&cpu, 0xDEADBEEFu);
            ra2_dispatch_call(&cpu, 0x100340fbu); /* dllmain_crt_dispatch() */

            RA2_LOG(RA2_LOG_STATS,
                    "[LOADER] HTEsport.dll CRT init done: ok=%u map_head=0x%08x\n",
                    cpu.eax, mem_r32(&cpu, 0x10090670u));
            if (cpu.eax == 0u) {
                fprintf(stderr, "[LOADER] FATAL: HTEsport.dll CRT init failed\n");
                ra2_halt_is_fatal = 1;
                longjmp(ra2_halt_jmp, 1);
            }
            cpu.eax = 0u;
            cpu.eip = 0u;
        }
        ra2_dispatch_call(&cpu, 0x007CD80Fu);
        RA2_LOG(RA2_LOG_STATS, "[LOADER] Entry returned normally: eax=0x%08x eip=0x%08x esp=0x%08x calls=%llu iat=%llu\n",
                cpu.eax, cpu.eip, cpu.esp,
                (unsigned long long)cpu.call_count,
                (unsigned long long)cpu.iat_count);
        rc = (int)(cpu.exit_code & 0xFFu);
    } else if (ra2_halt_is_fatal) {
        rc = RA2_AOT_ERR_GUEST_FATAL;
    } else {
        rc = (int)(cpu.exit_code & 0xFFu);
        if (ra2_aot_stop_requested()) rc = (int)ra2_aot_stop_code();
    }
    ra2_halt_jmp_valid = 0;
    g_running = 0;

    com_hle_flush_present_noyield(&cpu);
    ra2_host_dump_final_frame_if_needed();
    RA2_LOG(RA2_LOG_STATS, "[VIDEO] Summary: presented=%llu nonblack=%llu last_nonblack_seq=%llu\n",
            (unsigned long long)ra2_host_frames_presented,
            (unsigned long long)ra2_host_frames_nonblack,
            (unsigned long long)ra2_host_last_nonblack_seq);
    win32_print_stats();
    com_hle_print_stats();
    ra2_threads_print_stats();

    /* Restore the host present callback and release all guest/HAL resources
     * so subsequent sequential ra2_aot_run() calls start from a clean slate. */
    ra2_halt_set_cpu(NULL);
    ra2_video_set_present_callback(g_host_present_cb, g_host_present_ud);
    g_host_present_cb = NULL;
    g_host_present_ud = NULL;
    com_hle_shutdown();
    win32_close_all_handles();
    ra2_threads_shutdown();
    {
        ra2_win32_msg_t stale_msg;
        while (ra2_input_pop_message(&stale_msg)) {}
    }
    ra2_aot_debug_cpu = NULL;
    munmap(arena, (size_t)1ULL << 32);
    atomic_store_explicit(&g_stop_requested, 0, memory_order_release);
    atomic_store_explicit(&g_in_use, 0, memory_order_release);
    return rc;
}
