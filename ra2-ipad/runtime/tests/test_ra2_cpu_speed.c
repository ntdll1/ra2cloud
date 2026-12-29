/* Regression test for the end-of-match hang in gamemd fn_005cafc0 (CPU MHz
 * measurement used by the statistics writer). The original computes
 * (dt_ns * 100000) mod 2^32 / 100000000 and divides by it, so dt = 42950 ns
 * always yields a zero divisor. A fake clock makes that happen every time.
 *
 * Needs the real lifted library (game-derived, never in the repository):
 *   make -C ra2-ipad/runtime cpu-speed-test LIFTED_LIB=.../libra2_lifted.a */
#define _GNU_SOURCE
#include "cpu_state.h"
#include "mem.h"
#include "ra2_aot_internal.h"
#include "win32_shim.h"
#include <signal.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
extern const ra2_fn_entry_t ra2_fn_table[];
extern const size_t ra2_fn_table_count;
void ra2_dispatch_init(void);
void ra2_iat_populate_memory(CPU *c);

#define FN_VA        0x005cafc0u
#define RET_VA       0x00c0ffeeu
#define STACK_TOP    0x00180000u
#define EXPECT_MHZ   2000u
#define INT_DIV_ZERO 0xC0000094u

enum { R_RETURNED = 0, R_DIV_ZERO = 10, R_HUNG = 11, R_BAD_STATE = 12, R_BAD_VALUE = 13 };

static CPU g_c;
static uint64_t g_now;
static unsigned g_reads;

/* Linked with -Wl,--wrap=ra2_hal_time_ns: every read advances by 42950 ns. */
uint64_t __wrap_ra2_hal_time_ns(void);
uint64_t __wrap_ra2_hal_time_ns(void) {
    g_reads++;
    g_now += 42950u;
    return g_now;
}

/* After the silent divide-by-zero halt the guest loop spins forever. */
static void on_alarm(int sig) {
    (void)sig;
    _exit(g_c.halted && g_c.exit_code == INT_DIV_ZERO ? R_DIV_ZERO : R_HUNG);
}

static int run_child(lifted_fn_t direct) {
    fflush(NULL);
    pid_t pid = fork();
    if (pid == 0) {
        signal(SIGALRM, on_alarm);
        alarm(3);
        g_c.esp = STACK_TOP;
        g_c.ebx = 0x11111111u; g_c.esi = 0x22222222u;
        g_c.edi = 0x33333333u; g_c.ebp = 0x44444444u;
        push32(&g_c, RET_VA);
        if (direct) { g_c.eip = FN_VA; direct(&g_c); }
        else ra2_dispatch_call(&g_c, FN_VA);
        if (g_c.halted) _exit(g_c.exit_code == INT_DIV_ZERO ? R_DIV_ZERO : R_BAD_STATE);
        if (g_c.eip != RET_VA || g_c.esp != STACK_TOP || g_c.ebx != 0x11111111u ||
            g_c.esi != 0x22222222u || g_c.edi != 0x33333333u || g_c.ebp != 0x44444444u)
            _exit(R_BAD_STATE);
        printf("  returned %u MHz, clock reads=%u\n", g_c.eax, g_reads);
        fflush(NULL);
        _exit(g_c.eax == EXPECT_MHZ && g_reads == 0u ? R_RETURNED : R_BAD_VALUE);
    }
    int st = 0;
    if (pid < 0 || waitpid(pid, &st, 0) != pid || !WIFEXITED(st)) return -1;
    return WEXITSTATUS(st);
}

int main(void) {
    lifted_fn_t orig = NULL;
    for (size_t i = 0; i < ra2_fn_table_count; i++)
        if (ra2_fn_table[i].va == FN_VA) orig = ra2_fn_table[i].fn;
    if (!orig) { puts("CPU SPEED TEST FAILED: fn_005cafc0 not in table (lifted_stub linked?)"); return 2; }

    g_c.mem = mmap(NULL, (size_t)1 << 32, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (g_c.mem == MAP_FAILED) { perror("mmap"); return 2; }
    ra2_dispatch_init();
    ra2_iat_populate_memory(&g_c);

    int o = run_child(orig);
    printf("original lifted code, dt=42950 ns: rc=%d (want %d = divide by zero)\n", o, R_DIV_ZERO);
    int d = run_child(NULL);
    printf("through dispatcher,   dt=42950 ns: rc=%d (want %d = returned %u)\n", d, R_RETURNED, EXPECT_MHZ);
    int ok = o == R_DIV_ZERO && d == R_RETURNED;
    puts(ok ? "CPU SPEED TEST PASSED" : "CPU SPEED TEST FAILED");
    return ok ? 0 : 1;
}
