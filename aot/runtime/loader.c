#define _GNU_SOURCE
#include "cpu_state.h"
#include "ra2_log.h"
#include "guest_threads.h"
#include "mem.h"
#include "x87_fpu.h"
#include "win32_shim.h"
#include "ra2_aot.h"
#include "ra2_aot_internal.h"
#include "ra2_bridge_client.h"
#include "com_hle.h"
#include "ra2_hal.h"
#ifdef RA2_USE_SDL2
#include "ra2_linux_sdl2.h"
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
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include "ra2_darwin_compat.h"


/* Host-side hooks implemented in ra2_aot.c (frame dumps / counters). */
extern const char *ra2_host_dump_frames_dir;
extern const char *ra2_host_dump_last_frame;
extern uint64_t ra2_host_frames_presented;
extern uint64_t ra2_host_frames_nonblack;
extern uint64_t ra2_host_last_nonblack_seq;
void ra2_host_dump_final_frame_if_needed(void);

static CPU *g_sig_cpu = NULL;
#ifdef RA2_USE_SDL2
static int g_sdl2_active = 0;
#endif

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

/* SIGALRM (--max-seconds): ask the library to stop. ra2_aot_request_stop()
 * locks the HAL input mutex, which the interrupted thread may already hold
 * inside PeekMessageA, so only set the stop flag here. */
static void on_alrm(int s) {
    (void)s;
    ra2_aot_request_stop_async(0);
}

/* Thin-shell fallback: if ra2_aot_run() has not returned 5 seconds after a
 * stop request, print a short summary and leave with exit code 142.
 * This stays in the Linux thin shell; the library itself never exits. */
static atomic_int g_shell_run_returned = 0;

static void *stop_fallback_watchdog(void *arg) {
    (void)arg;
    while (!atomic_load_explicit(&g_shell_run_returned, memory_order_acquire)) {
        if (ra2_aot_stop_requested()) {
            struct timespec start, now;
            clock_gettime(CLOCK_MONOTONIC, &start);
            for (;;) {
                if (atomic_load_explicit(&g_shell_run_returned, memory_order_acquire))
                    return NULL;
                clock_gettime(CLOCK_MONOTONIC, &now);
                double elapsed = (double)(now.tv_sec - start.tv_sec) +
                                 (double)(now.tv_nsec - start.tv_nsec) / 1e9;
                if (elapsed >= 5.0) break;
                usleep(100000);
            }
            if (!atomic_load_explicit(&g_shell_run_returned, memory_order_acquire)) {
                fprintf(stderr,
                        "\n[LOADER] stop requested but ra2_aot_run did not return within 5s; forcing exit 142\n");
                fprintf(stderr, "[VIDEO] Summary: presented=%llu nonblack=%llu last_nonblack_seq=%llu\n",
                        (unsigned long long)ra2_host_frames_presented,
                        (unsigned long long)ra2_host_frames_nonblack,
                        (unsigned long long)ra2_host_last_nonblack_seq);
                win32_print_stats();
                com_hle_print_stats();
                ra2_threads_print_stats();
                _exit(142);
            }
            return NULL;
        }
        usleep(100000);
    }
    return NULL;
}

/* Print likely guest return addresses on the main guest stack: dwords in
 * the gamemd .text range whose preceding bytes are a call instruction.
 * Lifted code keeps no host frames for most guest calls, so this is the only
 * way to see which guest functions a stuck main thread is nested in. */
static void dump_guest_stack(const CPU *c) {
    if (!c || !c->mem) return;
    fprintf(stderr, "[GUEST] eip=0x%08x esp=0x%08x ebp=0x%08x calls=%llu\n",
            c->eip, c->esp, c->ebp, (unsigned long long)c->call_count);
    uint32_t sp = c->esp & ~3u;
    int shown = 0;
    for (uint32_t i = 0; i < 4096u && shown < 32; ++i) {
        uint32_t a = sp + i * 4u;
        if (a < sp) break;
        uint32_t v;
        memcpy(&v, c->mem + a, 4);
        if (v < 0x00401006u || v >= 0x007e1000u) continue;
        const uint8_t *p = c->mem + v;
        int is_call = (p[-5] == 0xE8) ||
                      (p[-6] == 0xFF && (p[-5] & 0x38) == 0x10) ||
                      (p[-3] == 0xFF && (p[-2] & 0x38) == 0x10) ||
                      (p[-2] == 0xFF && (p[-1] & 0x38) == 0x10 && (p[-1] & 0xC0) == 0xC0);
        if (!is_call) continue;
        fprintf(stderr, "[GUEST] [esp+0x%x] ret=0x%08x\n", i * 4u, v);
        ++shown;
    }
}

/* SIGUSR1: sample the guest stack without stopping the process. */
static void on_usr1(int s) {
    (void)s;
    dump_guest_stack(ra2_aot_debug_cpu);
}

static void on_sig(int s) {
    if (!g_sig_cpu) g_sig_cpu = ra2_aot_debug_cpu;
    dump_guest_stack(g_sig_cpu);
    if (g_sig_cpu) {
        fprintf(stderr, "\n[SIGNAL %d] eip=0x%08x calls=%llu iat=%llu frames=%llu nonblack=%llu\n",
                s, g_sig_cpu->eip,
                (unsigned long long)g_sig_cpu->call_count,
                (unsigned long long)g_sig_cpu->iat_count,
                (unsigned long long)ra2_host_frames_presented,
                (unsigned long long)ra2_host_frames_nonblack);
    }
    ra2_host_dump_final_frame_if_needed();
    { void *bt[20]; int n = backtrace(bt, 20); backtrace_symbols_fd(bt, n, 2); }
    win32_print_stats();
    com_hle_print_stats();
    ra2_threads_print_stats();
    _exit(128 + s);
}

#ifdef RA2_USE_SDL2
/* Host present callback: pump SDL2 events/present on every guest present. */
static void shell_present_cb(const ra2_frame_view_t *fv, void *user_data) {
    (void)fv; (void)user_data;
    if (g_sdl2_active) (void)ra2_linux_sdl2_poll();
}
#endif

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
        sdl_cfg.dump_first_ppm = ra2_host_dump_last_frame;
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
            (unsigned long long)ra2_host_frames_presented,
            (unsigned long long)ra2_host_frames_nonblack);
    return 0;
}


int main(int argc, char **argv) {
    const char *cmdline = NULL; /* NULL -> library default "gamemd-spawn.exe -SPAWN" */
    const char *env_baked = getenv("RA2_BAKED_DIR");
    const char *baked_dir = (env_baked && env_baked[0]) ? env_baked : "baked";
    const char *env_game = getenv("RA2_GAME_DIR");
    const char *game_dir = (env_game && env_game[0]) ? env_game : ".";
    const char *env_user = getenv("RA2_USER_DIR");
    const char *user_dir = (env_user && env_user[0]) ? env_user : NULL;
    const char *bridge_host = NULL;
    int bridge_port = 0;
    const char *bridge_token_env = "RA2OL_API_TOKEN";
    int bridge_wait_sec = 300;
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
        } else if (strcmp(argv[i], "--game-dir") == 0 && i + 1 < argc) {
            game_dir = argv[++i];
        } else if (strcmp(argv[i], "--user-dir") == 0 && i + 1 < argc) {
            user_dir = argv[++i];
        } else if (strcmp(argv[i], "--dump-frames") == 0 && i + 1 < argc) {
            ra2_host_dump_frames_dir = argv[++i];
            mkdir(ra2_host_dump_frames_dir, 0755);
        } else if (strcmp(argv[i], "--dump-last-frame") == 0 && i + 1 < argc) {
            ra2_host_dump_last_frame = argv[++i];
        } else if (strcmp(argv[i], "--max-seconds") == 0 && i + 1 < argc) {
            max_seconds = (unsigned int)atoi(argv[++i]);
        } else if (strcmp(argv[i], "--bridge-host") == 0 && i + 1 < argc) {
            bridge_host = argv[++i];
        } else if (strcmp(argv[i], "--bridge-port") == 0 && i + 1 < argc) {
            bridge_port = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--bridge-token-env") == 0 && i + 1 < argc) {
            bridge_token_env = argv[++i];
        } else if (strcmp(argv[i], "--bridge-wait") == 0 && i + 1 < argc) {
            bridge_wait_sec = atoi(argv[++i]);
        }
    }

    ra2_hal_config_t hal_cfg;
    ra2_hal_default_config(&hal_cfg);
    ra2_hal_init(&hal_cfg);

    if (smoke_mode) {
        uint8_t *arena = mmap(NULL, (size_t)1ULL << 32,
                              PROT_READ | PROT_WRITE,
                              MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE,
                              -1, 0);
        if (arena == MAP_FAILED) { perror("mmap 4GB arena"); return 1; }
        CPU cpu;
        memset(&cpu, 0, sizeof(cpu));
        cpu.mem = arena;
        x87_init(&cpu);
        int rc = run_smoke_test(&cpu, use_sdl2, enable_audio, win_w, win_h);
        ra2_hal_shutdown();
        munmap(arena, (size_t)1ULL << 32);
        return rc;
    }

    int bridge_active = (bridge_host && bridge_host[0] && bridge_port > 0);
    ra2_bridge_cfg_t bridge_cfg;
    ra2_launch_job_t bridge_job;
    const char *bridge_dir = (user_dir && user_dir[0]) ? user_dir : game_dir;
    memset(&bridge_cfg, 0, sizeof(bridge_cfg));
    memset(&bridge_job, 0, sizeof(bridge_job));
    if (bridge_active) {
        if (user_dir && user_dir[0]) mkdir(user_dir, 0700);
        snprintf(bridge_cfg.host, sizeof(bridge_cfg.host), "%s", bridge_host);
        bridge_cfg.port = bridge_port;
        const char *tok = (bridge_token_env && bridge_token_env[0]) ? getenv(bridge_token_env) : NULL;
        if (tok && tok[0]) snprintf(bridge_cfg.token, sizeof(bridge_cfg.token), "%s", tok);
        struct timespec ts_start, ts_now;
        clock_gettime(CLOCK_MONOTONIC, &ts_start);
        int got_job = 0;
        for (;;) {
            int slice = 25;
            if (bridge_wait_sec > 0) {
                clock_gettime(CLOCK_MONOTONIC, &ts_now);
                int elapsed = (int)(ts_now.tv_sec - ts_start.tv_sec);
                int rem = bridge_wait_sec - elapsed;
                if (rem <= 0) break;
                if (rem < slice) slice = rem;
            }
            int prc = ra2_bridge_poll_launch(&bridge_cfg, slice, bridge_dir, &bridge_job);
            if (prc == 1) {
                got_job = 1;
                break;
            }
            if (prc < 0) {
                fprintf(stderr, "[BRIDGE] poll error on %s:%d; retrying in 2s...\n", bridge_host, bridge_port);
                sleep(2);
            }
        }
        if (!got_job) {
            fprintf(stderr, "[BRIDGE] Timed out waiting for launch job from %s:%d\n", bridge_host, bridge_port);
            ra2_hal_shutdown();
            return 2;
        }
        fprintf(stderr, "[BRIDGE] Claimed job_id=%s (%d files written to %s)\n",
                bridge_job.job_id, bridge_job.files_written, bridge_dir);
        if (!cmdline && bridge_job.cmd[0] && strcasestr(bridge_job.cmd, "-SPAWN") != NULL) {
            cmdline = bridge_job.cmd;
        }
    }

#ifdef RA2_USE_SDL2
    if (use_sdl2) {
        ra2_linux_sdl2_config_t sdl_cfg;
        ra2_linux_sdl2_default_config(&sdl_cfg);
        sdl_cfg.title = "Red Alert 2 (AOT Native)";
        sdl_cfg.window_width = win_w;
        sdl_cfg.window_height = win_h;
        sdl_cfg.enable_audio = (enable_audio != 0);
        sdl_cfg.dump_first_ppm = ra2_host_dump_last_frame;
        if (ra2_linux_sdl2_start(&sdl_cfg) == 0) {
            g_sdl2_active = 1;
            win32_set_ui_poll_callback(ra2_linux_sdl2_poll);
            ra2_video_set_present_callback(shell_present_cb, NULL);
            fprintf(stderr, "[LOADER] SDL2 interactive frontend started (audio=%s)\n",
                    enable_audio ? "on" : "off");
        } else {
            fprintf(stderr, "[LOADER] Warning: SDL2 frontend failed to start; continuing headless\n");
        }
    }
#endif

    fprintf(stderr, "[LOADER] Booting gamemd-spawn.exe @ 0x007cd80f (cmdline: %s)\n",
            cmdline ? cmdline : "gamemd-spawn.exe -SPAWN");

    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);
    signal(SIGALRM, on_alrm);
    signal(SIGUSR1, on_usr1);
    stack_t ss = { .ss_sp = g_altstack, .ss_size = sizeof(g_altstack), .ss_flags = 0 };
    sigaltstack(&ss, NULL);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = on_segv;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigaction(SIGSEGV, &sa, NULL);
    if (max_seconds > 0) alarm(max_seconds);

    ra2_aot_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.struct_size = sizeof(cfg);
    cfg.game_dir = game_dir;
    cfg.baked_dir = baked_dir;
    cfg.user_dir = user_dir;
    cfg.command_line = cmdline;
    cfg.video_width = 0;
    cfg.video_height = 0;
    cfg.flags = 0;
    pthread_t watchdog;
    if (pthread_create(&watchdog, NULL, stop_fallback_watchdog, NULL) == 0) {
        pthread_detach(watchdog);
    } else {
        fprintf(stderr, "[LOADER] Warning: stop fallback watchdog failed to start\n");
    }
    int rc = ra2_aot_run(&cfg);
    atomic_store_explicit(&g_shell_run_returned, 1, memory_order_release);
    alarm(0);

    ra2_host_dump_final_frame_if_needed();
    fprintf(stderr, "[VIDEO] Summary: presented=%llu nonblack=%llu last_nonblack_seq=%llu\n",
            (unsigned long long)ra2_host_frames_presented,
            (unsigned long long)ra2_host_frames_nonblack,
            (unsigned long long)ra2_host_last_nonblack_seq);
    if (rc < 0) fprintf(stderr, "[LOADER] ra2_aot_run returned %d\n", rc);
#ifdef RA2_USE_SDL2
    if (g_sdl2_active) {
        win32_set_ui_poll_callback(NULL);
        g_sdl2_active = 0;
        ra2_linux_sdl2_stop();
    }
#endif
    ra2_hal_shutdown();
    int exit_status = rc < 0 ? 128 + (-rc) : (rc & 0xFF);
    if (bridge_active) {
        static const unsigned int backoffs[4] = { 0u, 1u, 2u, 4u };
        int drc = RA2_BRIDGE_ERR;
        for (int att = 0; att < 4; att++) {
            if (backoffs[att] > 0u) sleep(backoffs[att]);
            drc = ra2_bridge_post_done(&bridge_cfg, bridge_job.job_id, exit_status, bridge_dir);
            if (drc == RA2_BRIDGE_OK || drc == RA2_BRIDGE_NO_STATS) break;
        }
        fprintf(stderr, "[BRIDGE] Reported job_id=%s exit=%d post_done_rc=%d\n",
                bridge_job.job_id, exit_status, drc);
        if (drc == RA2_BRIDGE_ERR && exit_status == 0) exit_status = 3;
    }
    return exit_status;
}
