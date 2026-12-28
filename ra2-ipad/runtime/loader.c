#define _GNU_SOURCE
#include "cpu_state.h"
#include "mem.h"
#include "x87_fpu.h"
#include "win32_shim.h"
#include "com_hle.h"
#include "../ipad/ra2_hal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <signal.h>
#include <execinfo.h>

static CPU *g_sig_cpu = NULL;
static const char *g_dump_frames_dir = NULL;
static const char *g_dump_last_frame = NULL;
static uint64_t g_frames_presented = 0;
static uint64_t g_frames_nonblack = 0;
static uint64_t g_last_nonblack_seq = 0;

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
    if (g_frames_presented <= 10 || (g_frames_presented % 10 == 0)) {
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
    fprintf(stderr, "[LOADER] Mapped %s (%ld bytes) @ 0x%08x\n", path, (long)st.st_size, base_va);
    return 0;
}

int main(int argc, char **argv) {
    const char *cmdline = "gamemd-baked.exe -SPAWN";
    const char *exe_path = "C:\\HTRA2Game\\gamemd-baked.exe";
    const char *baked_dir = "/workspace/ra2-ipad/baked";
    unsigned int max_seconds = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--trace-iat") == 0) {
            ra2_trace_iat = 1;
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

    char path_exe[512], path_dll[512];
    snprintf(path_exe, sizeof(path_exe), "%s/gamemd_baked.bin", baked_dir);
    snprintf(path_dll, sizeof(path_dll), "%s/htesport_baked.bin", baked_dir);

    if (load_bin(arena, path_exe, 0x00400000u) != 0) return 1;
    if (load_bin(arena, path_dll, 0x10000000u) != 0) return 1;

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

    ra2_dispatch_init();
    ra2_iat_populate_memory(&cpu);
    ra2_hal_config_t hal_cfg;
    ra2_hal_default_config(&hal_cfg);
    ra2_hal_init(&hal_cfg);
    ra2_video_set_present_callback(on_video_present, NULL);
    com_hle_init(&cpu);
    win32_init(&cpu, cmdline, exe_path);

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
    ra2_hal_shutdown();
    munmap(arena, (size_t)1ULL << 32);
    return (int)(cpu.exit_code & 0xFFu);
}
