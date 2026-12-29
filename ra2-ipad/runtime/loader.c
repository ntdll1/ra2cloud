#define _GNU_SOURCE
#include "cpu_state.h"
#include "ra2_log.h"
#include "guest_threads.h"
#include "mem.h"
#include "x87_fpu.h"
#include "win32_shim.h"
#include "com_hle.h"
#include "../ipad/ra2_hal.h"
#ifdef RA2_USE_SDL2
#include "../ipad/linux_frontend/ra2_linux_sdl2.h"
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <signal.h>
#include <execinfo.h>
#include "ra2_darwin_compat.h"

static CPU *g_sig_cpu = NULL;
static const char *g_dump_frames_dir = NULL;
static const char *g_dump_last_frame = NULL;
static uint64_t g_frames_presented = 0;
static uint64_t g_frames_nonblack = 0;
static uint64_t g_last_nonblack_seq = 0;
#ifdef RA2_USE_SDL2
static int g_sdl2_active = 0;
#endif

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

static int frame_is_nonblack(const ra2_frame_view_t *fv, uint64_t *out_nonblack_px) {
    uint64_t nb = 0;
    for (uint32_t y = 0; y < fv->height; y += 2) {
        const uint8_t *row = fv->bgra_pixels + (size_t)y * fv->pitch;
        for (uint32_t x = 0; x < fv->width; x += 2) {
            if ((row[x * 4 + 0] | row[x * 4 + 1] | row[x * 4 + 2]) != 0) nb++;
        }
    }
    if (out_nonblack_px) *out_nonblack_px = nb;
    return nb > 100;
}

static void on_video_present(const ra2_frame_view_t *fv, void *user_data) {
    (void)user_data;
    g_frames_presented++;
    /* Scheduling point for cooperative guest threads (audio/streamer/mouse). */
    ra2_thread_yield();
    uint64_t nb = 0;
    int nonblack = frame_is_nonblack(fv, &nb);
    if (nonblack) {
        g_frames_nonblack++;
        g_last_nonblack_seq = fv->frame_seq;
        if (g_dump_last_frame) {
            write_bgra_ppm(g_dump_last_frame, fv->bgra_pixels, fv->width, fv->height, fv->pitch);
        }
    }
    if (g_dump_frames_dir) {
        char p[512];
        snprintf(p, sizeof(p), "%s/frame_%04llu.ppm", g_dump_frames_dir, (unsigned long long)fv->frame_seq);
        write_bgra_ppm(p, fv->bgra_pixels, fv->width, fv->height, fv->pitch);
    }
#ifdef RA2_USE_SDL2
    if (g_sdl2_active) {
        (void)ra2_linux_sdl2_poll();
    }
#endif
    if ((ra2_log_mask & RA2_LOG_VIDEO) && (g_frames_presented <= 10 || (g_frames_presented % 10 == 0))) {
        fprintf(stderr, "[VIDEO] Present #%llu (%ux%u, nonblack_sample=%llu%s)\n",
                (unsigned long long)g_frames_presented, fv->width, fv->height,
                (unsigned long long)nb, nonblack ? " NON-BLACK" : " black");
    }
}

static void dump_final_frame_if_needed(void) {
    if (!g_dump_last_frame || g_frames_nonblack > 0) return;
    ra2_frame_view_t fv;
    if (ra2_video_acquire_frame(&fv)) {
        write_bgra_ppm(g_dump_last_frame, fv.bgra_pixels, fv.width, fv.height, fv.pitch);
        ra2_video_release_frame();
    }
}

static uint8_t g_altstack[65536];
static void on_segv(int s, siginfo_t *si, void *uc) {
    (void)uc;
    fprintf(stderr, "\n[SIGSEGV %d] fault_addr=%p arena=%p eip=0x%08x esp=0x%08x calls=%llu iat=%llu\n",
            s, si ? si->si_addr : NULL, g_sig_cpu ? (void*)g_sig_cpu->mem : NULL,
            g_sig_cpu ? g_sig_cpu->eip : 0, g_sig_cpu ? g_sig_cpu->esp : 0,
            g_sig_cpu ? (unsigned long long)g_sig_cpu->call_count : 0ULL,
            g_sig_cpu ? (unsigned long long)g_sig_cpu->iat_count : 0ULL);
    void *bt[24];
    int n = backtrace(bt, 24);
    backtrace_symbols_fd(bt, n, 2);
    _exit(128 + s);
}
static void on_sig(int s) {
    if (g_sig_cpu) {
        fprintf(stderr, "\n[SIGNAL %d] eip=0x%08x calls=%llu iat=%llu frames=%llu nonblack=%llu\n",
                s, g_sig_cpu->eip,
                (unsigned long long)g_sig_cpu->call_count,
                (unsigned long long)g_sig_cpu->iat_count,
                (unsigned long long)g_frames_presented,
                (unsigned long long)g_frames_nonblack);
    }
    dump_final_frame_if_needed();
    { void *bt[20]; int n = backtrace(bt, 20); backtrace_symbols_fd(bt, n, 2); }
    win32_print_stats();
    com_hle_print_stats();
    ra2_threads_print_stats();
    _exit(s == SIGALRM ? 0 : (128 + s));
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

static int run_smoke_test(CPU *cpu, int use_sdl2, int enable_audio, uint32_t win_w, uint32_t win_h) {
    fprintf(stderr, "[SMOKE] Starting AOT runtime + SoftFloat 3e + HAL%s smoke test...\n",
            use_sdl2 ? " + SDL2" : "");

    /* 1. Verify 4GB guest arena read/write */
    mem_w32(cpu, 0x00400000u, 0x52413231u);
    mem_w32(cpu, 0x10000000u, 0x48544553u);
    if (mem_r32(cpu, 0x00400000u) != 0x52413231u || mem_r32(cpu, 0x10000000u) != 0x48544553u) {
        fprintf(stderr, "[SMOKE] FAIL: guest arena read/write mismatch\n");
        return 1;
    }

    /* 2. Verify SoftFloat 3e 80-bit x87 determinism (bit-exact across x86_64 & aarch64) */
    x87_init(cpu);
    x87_push_one(cpu);
    x87_push_i32(cpu, 3);
    x87_div_st(cpu, 1, 0, 0, 1); /* ST(0) = 1.0 / 3.0 */
    uint8_t div_bytes[10];
    x87_st0_to_f80(cpu, div_bytes);
    const uint8_t expect_div[10] = { 0xAB, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xFD, 0x3F };
    if (memcmp(div_bytes, expect_div, 10) != 0) {
        fprintf(stderr, "[SMOKE] FAIL: x87 1.0/3.0 mismatch: %02x%02x%02x%02x%02x%02x%02x%02x %02x%02x\n",
                div_bytes[0], div_bytes[1], div_bytes[2], div_bytes[3], div_bytes[4],
                div_bytes[5], div_bytes[6], div_bytes[7], div_bytes[8], div_bytes[9]);
        return 1;
    }
    x87_pop(cpu);

    x87_push_i32(cpu, 2);
    x87_fsqrt(cpu);
    uint8_t sqrt2_bytes[10];
    x87_st0_to_f80(cpu, sqrt2_bytes);
    const uint8_t expect_sqrt2[10] = { 0x84, 0x64, 0xDE, 0xF9, 0x33, 0xF3, 0x04, 0xB5, 0xFF, 0x3F };
    if (memcmp(sqrt2_bytes, expect_sqrt2, 10) != 0) {
        fprintf(stderr, "[SMOKE] FAIL: x87 sqrt(2.0) mismatch: %02x%02x%02x%02x%02x%02x%02x%02x %02x%02x\n",
                sqrt2_bytes[0], sqrt2_bytes[1], sqrt2_bytes[2], sqrt2_bytes[3], sqrt2_bytes[4],
                sqrt2_bytes[5], sqrt2_bytes[6], sqrt2_bytes[7], sqrt2_bytes[8], sqrt2_bytes[9]);
        return 1;
    }
    x87_pop(cpu);
    fprintf(stderr, "[SMOKE] PASS: SoftFloat 3e 80-bit x87 (1/3 and sqrt(2)) bit-exact\n");

    /* 3. Verify HAL video + audio + input + SDL2 frontend */
    if (ra2_video_set_mode(640u, 480u, RA2_PIXFMT_RGB565) != 0) {
        fprintf(stderr, "[SMOKE] FAIL: ra2_video_set_mode(640x480 RGB565)\n");
        return 1;
    }

#ifdef RA2_USE_SDL2
    if (use_sdl2) {
        ra2_linux_sdl2_config_t sdl_cfg;
        ra2_linux_sdl2_default_config(&sdl_cfg);
        sdl_cfg.title = "RA2 AOT Runner Smoke Test";
        sdl_cfg.window_width = win_w ? win_w : 640u;
        sdl_cfg.window_height = win_h ? win_h : 480u;
        sdl_cfg.enable_audio = (enable_audio != 0);
        sdl_cfg.dump_first_ppm = g_dump_last_frame;
        if (ra2_linux_sdl2_start(&sdl_cfg) != 0) {
            fprintf(stderr, "[SMOKE] FAIL: ra2_linux_sdl2_start failed\n");
            return 1;
        }
        g_sdl2_active = 1;
        win32_set_ui_poll_callback(ra2_linux_sdl2_poll);
    }
#else
    (void)use_sdl2; (void)enable_audio; (void)win_w; (void)win_h;
#endif

    for (uint32_t f = 0; f < 3u; f++) {
        ra2_surface_lock_t lk;
        memset(&lk, 0, sizeof(lk));
        if (ra2_video_lock(&lk) != 0 || !lk.pixels) {
            fprintf(stderr, "[SMOKE] FAIL: ra2_video_lock frame %u\n", f);
            return 1;
        }
        for (uint32_t y = 0; y < 480u; y++) {
            uint16_t *row = (uint16_t *)((uint8_t *)lk.pixels + (size_t)y * lk.pitch);
            for (uint32_t x = 0; x < 640u; x++) {
                uint16_t r = (uint16_t)(((x + f * 32u) >> 4) & 31u);
                uint16_t g = (uint16_t)((y >> 3) & 63u);
                uint16_t b = (uint16_t)(((f * 10u) + 8u) & 31u);
                row[x] = (uint16_t)((r << 11) | (g << 5) | b);
            }
        }
        ra2_video_unlock(NULL);
        ra2_video_present();
    }

    /* Audio buffer creation, lock/write, play, and mix */
    ra2_audio_desc_t adesc = { 22050u, 2u, 16u, 4096u };
    ra2_audio_buf_t abuf = ra2_audio_create_buffer(&adesc);
    if (abuf < 0) {
        fprintf(stderr, "[SMOKE] FAIL: ra2_audio_create_buffer\n");
        return 1;
    }
    ra2_audio_lock_t alk;
    memset(&alk, 0, sizeof(alk));
    if (ra2_audio_lock(abuf, 0u, 4096u, &alk) == 0 && alk.ptr1) {
        int16_t *samples = (int16_t *)alk.ptr1;
        for (uint32_t i = 0; i < alk.bytes1 / 2u; i++) {
            samples[i] = (int16_t)((i & 32u) ? 4000 : -4000);
        }
        ra2_audio_unlock(abuf, &alk);
    }
    ra2_audio_play(abuf, RA2_AUDIO_PLAY_LOOPING);
    int16_t mix_out[512];
    memset(mix_out, 0, sizeof(mix_out));
    ra2_audio_render_frames(mix_out, 256u);
    int nonzero_audio = 0;
    for (int i = 0; i < 512; i++) {
        if (mix_out[i] != 0) { nonzero_audio = 1; break; }
    }
    ra2_audio_stop(abuf);
    ra2_audio_destroy_buffer(abuf);
    if (!nonzero_audio) {
        fprintf(stderr, "[SMOKE] FAIL: audio mix produced silence\n");
        return 1;
    }

#ifdef RA2_USE_SDL2
    if (g_sdl2_active) {
        (void)ra2_linux_sdl2_poll();
        uint64_t sdl_frames = ra2_linux_sdl2_presented_frames();
        fprintf(stderr, "[SMOKE] PASS: SDL2 presented=%llu frames, audio mix active\n",
                (unsigned long long)sdl_frames);
        win32_set_ui_poll_callback(NULL);
        g_sdl2_active = 0;
        ra2_linux_sdl2_stop();
        if (sdl_frames < 1u) {
            fprintf(stderr, "[SMOKE] FAIL: SDL2 presented 0 frames\n");
            return 1;
        }
    }
#endif

    fprintf(stderr, "[SMOKE] ALL CHECKS PASSED (presented=%llu nonblack=%llu)\n",
            (unsigned long long)g_frames_presented,
            (unsigned long long)g_frames_nonblack);
    return 0;
}

int main(int argc, char **argv) {
    const char *cmdline = "gamemd-baked.exe -SPAWN";
    const char *exe_path = "C:\\HTRA2Game\\gamemd-baked.exe";
    const char *env_baked = getenv("RA2_BAKED_DIR");
    const char *baked_dir = (env_baked && env_baked[0]) ? env_baked : "baked";
    unsigned int max_seconds = 0;
    ra2_log_init();
    if (ra2_log_mask & RA2_LOG_IAT) ra2_trace_iat = 1;
    int smoke_mode = 0;
#ifdef RA2_USE_SDL2
    int use_sdl2 = 1;
#else
    int use_sdl2 = 0;
#endif
    int enable_audio = 1;
    uint32_t win_w = 0, win_h = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--trace-iat") == 0) {
            ra2_trace_iat = 1;
        } else if (strcmp(argv[i], "--smoke") == 0) {
            smoke_mode = 1;
        } else if (strcmp(argv[i], "--sdl2") == 0) {
            use_sdl2 = 1;
        } else if (strcmp(argv[i], "--no-sdl2") == 0) {
            use_sdl2 = 0;
        } else if (strcmp(argv[i], "--no-audio") == 0) {
            enable_audio = 0;
        } else if (strcmp(argv[i], "--window-size") == 0 && i + 1 < argc) {
            unsigned int w = 0, h = 0;
            if (sscanf(argv[++i], "%ux%u", &w, &h) == 2 && w > 0 && h > 0) {
                win_w = w;
                win_h = h;
            }
        } else if (strcmp(argv[i], "--cmdline") == 0 && i + 1 < argc) {
            cmdline = argv[++i];
        } else if (strcmp(argv[i], "--baked-dir") == 0 && i + 1 < argc) {
            baked_dir = argv[++i];
        } else if (strcmp(argv[i], "--dump-frames") == 0 && i + 1 < argc) {
            g_dump_frames_dir = argv[++i];
            mkdir(g_dump_frames_dir, 0755);
        } else if (strcmp(argv[i], "--dump-last-frame") == 0 && i + 1 < argc) {
            g_dump_last_frame = argv[++i];
        } else if (strcmp(argv[i], "--max-seconds") == 0 && i + 1 < argc) {
            max_seconds = (unsigned int)atoi(argv[++i]);
        }
    }

    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32,
                          PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE,
                          -1, 0);
    if (arena == MAP_FAILED) { perror("mmap 4GB arena"); return 1; }

    CPU cpu;
    memset(&cpu, 0, sizeof(cpu));
    cpu.mem = arena;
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
    if (!smoke_mode) {
        char path_exe[512], path_dll[512];
        snprintf(path_exe, sizeof(path_exe), "%s/gamemd_baked.bin", baked_dir);
        snprintf(path_dll, sizeof(path_dll), "%s/htesport_baked.bin", baked_dir);
        if (load_bin(arena, path_exe, 0x00400000u) != 0 ||
            load_bin(arena, path_dll, 0x10000000u) != 0) {
            munmap(arena, (size_t)1ULL << 32);
            return 1;
        }
    }

    ra2_dispatch_init();
    ra2_iat_populate_memory(&cpu);
    ra2_hal_config_t hal_cfg;
    ra2_hal_default_config(&hal_cfg);
    ra2_hal_init(&hal_cfg);
    ra2_video_set_present_callback(on_video_present, NULL);
    com_hle_init(&cpu);
    win32_init(&cpu, cmdline, exe_path);

    if (smoke_mode) {
        int rc = run_smoke_test(&cpu, use_sdl2, enable_audio, win_w, win_h);
        ra2_hal_shutdown();
        munmap(arena, (size_t)1ULL << 32);
        return rc;
    }


#ifdef RA2_USE_SDL2
    if (use_sdl2) {
        ra2_linux_sdl2_config_t sdl_cfg;
        ra2_linux_sdl2_default_config(&sdl_cfg);
        sdl_cfg.title = "Red Alert 2 (AOT Native)";
        sdl_cfg.window_width = win_w;
        sdl_cfg.window_height = win_h;
        sdl_cfg.enable_audio = (enable_audio != 0);
        sdl_cfg.dump_first_ppm = g_dump_last_frame;
        if (ra2_linux_sdl2_start(&sdl_cfg) == 0) {
            g_sdl2_active = 1;
            win32_set_ui_poll_callback(ra2_linux_sdl2_poll);
            fprintf(stderr, "[LOADER] SDL2 interactive frontend started (audio=%s)\n",
                    enable_audio ? "on" : "off");
        } else {
            fprintf(stderr, "[LOADER] Warning: SDL2 frontend failed to start; continuing headless\n");
        }
    }
#endif

    fprintf(stderr, "[LOADER] Booting gamemd-spawn.exe @ 0x007cd80f (cmdline: %s)\n", cmdline);

    g_sig_cpu = &cpu;
    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);
    signal(SIGALRM, on_sig);
    stack_t ss = { .ss_sp = g_altstack, .ss_size = sizeof(g_altstack), .ss_flags = 0 };
    sigaltstack(&ss, NULL);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = on_segv;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigaction(SIGSEGV, &sa, NULL);
    if (max_seconds > 0) alarm(max_seconds);

    ra2_halt_jmp_valid = 1;
    if (setjmp(ra2_halt_jmp) == 0) {
        ra2_dispatch_call(&cpu, 0x007CD80Fu);
        fprintf(stderr, "[LOADER] Entry returned normally: eax=0x%08x eip=0x%08x esp=0x%08x calls=%llu iat=%llu\n",
                cpu.eax, cpu.eip, cpu.esp,
                (unsigned long long)cpu.call_count,
                (unsigned long long)cpu.iat_count);
    }
    ra2_halt_jmp_valid = 0;

    dump_final_frame_if_needed();
    fprintf(stderr, "[VIDEO] Summary: presented=%llu nonblack=%llu last_nonblack_seq=%llu\n",
            (unsigned long long)g_frames_presented,
            (unsigned long long)g_frames_nonblack,
            (unsigned long long)g_last_nonblack_seq);
    win32_print_stats();
    com_hle_print_stats();
#ifdef RA2_USE_SDL2
    if (g_sdl2_active) {
        win32_set_ui_poll_callback(NULL);
        g_sdl2_active = 0;
        ra2_linux_sdl2_stop();
    }
#endif
    ra2_hal_shutdown();
    munmap(arena, (size_t)1ULL << 32);
    return (int)(cpu.exit_code & 0xFFu);
}
