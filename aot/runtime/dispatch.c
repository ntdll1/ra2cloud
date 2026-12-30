#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"
#include "com_hle.h"
#include "iat_table.h"
#include "ra2_aot_internal.h"
#include "guest_threads.h"
#include "ra2_hal_input.h"
#include <stdio.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
extern const ra2_fn_entry_t ra2_fn_table[];
extern const size_t ra2_fn_table_count;

jmp_buf ra2_halt_jmp;
static void ra2_halt_common(CPU *c);
int ra2_halt_jmp_valid = 0;

/* Open-addressed hash table: 262144 slots for deduplicated entry points (O(1) lookup) */
#define HT_BITS 18
#define HT_SIZE (1u << HT_BITS)
#define HT_MASK (HT_SIZE - 1u)

static uint32_t    ht_va[HT_SIZE];
static lifted_fn_t ht_fn[HT_SIZE];

static inline uint32_t hash_va(uint32_t va) {
    va ^= va >> 16;
    va *= 0x85ebca6bu;
    va ^= va >> 13;
    return va & HT_MASK;
}

/* Cooperative-threading-safe replacement for gamemd fn_00409ff0 (audio worker
 * shutdown). The original x86 spins tightly on while (!*(uint32_t*)0x87e858)
 * without yielding, which deadlocks under cooperative guest coroutines because
 * the audio worker thread (0x004095b0) never gets scheduled to set 0x87e858. */
static void hle_audio_shutdown_00409ff0(CPU *c) {
    c->eax = mem_r32(c, 0x0087e89cu);
    if (c->eax != 0u) {
        c->ecx = mem_r32(c, c->eax);
        push32(c, c->eax);
        uint32_t tgt = mem_r32(c, c->ecx + 0x8u);
        push32(c, 0x00409fffu);
        ra2_dispatch_call(c, tgt);
        mem_w32(c, 0x0087e89cu, 0u);
    }
    c->eax = mem_r32(c, 0x0087e898u);
    if (c->eax != 0u) {
        int32_t ref = (int32_t)mem_r32(c, 0x0087e878u) - 1;
        if (ref < 0) ref = 0;
        mem_w32(c, 0x0087e878u, (uint32_t)ref);
        if (ref == 0) {
            mem_w32(c, 0x0087e850u, 1u);
            for (int spins = 0; mem_r32(c, 0x0087e858u) == 0u && spins < 5000; spins++) {
                ra2_aot_check_stop();
                ra2_thread_sleep(1u);
            }
            c->eax = mem_r32(c, 0x0087e86cu);
            push32(c, 0x1388u);
            push32(c, c->eax);
            push32(c, 0x0040a061u);
            ra2_call_iat(c, 0x007e11dcu); /* KERNEL32.dll!WaitForSingleObject */
            c->ecx = mem_r32(c, 0x0087e86cu);
            push32(c, c->ecx);
            push32(c, 0x0040a06eu);
            ra2_call_iat(c, 0x007e11e0u); /* KERNEL32.dll!CloseHandle */
            mem_w32(c, 0x0087e898u, 0u);
        }
    }
    push32(c, 0x0087e880u);
    push32(c, 0x0040a083u);
    ra2_call_iat(c, 0x007e11e4u); /* KERNEL32.dll!DeleteCriticalSection */
    c->eip = pop32(c);
}

/* Fixed-result replacement for gamemd fn_005cafc0 (CPU MHz measurement).
 * With our 1 GHz QueryPerformanceFrequency the original computes
 * (dt_ns * 100000) mod 2^32 / 100000000, which is 0 for some dt >= 42950 ns,
 * then divides by it. That halted the guest silently while writing stats.dmp.
 * The result was synthetic anyway (rdtsc is derived from call_count) and only
 * feeds the stats CPS field and the startup machine profile text. */
#define RA2_FIXED_CPU_MHZ 2000u
static void hle_cpu_mhz_005cafc0(CPU *c) {
    c->eax = RA2_FIXED_CPU_MHZ;
    c->eip = pop32(c);
}

/* gamemd fn_0048d080 is the idle callback of the game's busy-wait loops. In
 * campaign and skirmish (GameMode 0/5) it neither sleeps nor pumps messages.
 * Several of these loops wait for audio that only the worker thread
 * (0x004095b0) can finish, so without a yield they spin until their timeout
 * while the looping DirectSound rings replay stale data. Yield only for those
 * loops; every other caller keeps its previous scheduling. */
static lifted_fn_t g_orig_0048d080;

static int is_audio_wait_site(uint32_t ret_va) {
    switch (ret_va) {
    case 0x004070e6u: /* volume fade-out */
    case 0x0040812eu: /* stream fade-out */
    case 0x004f864eu: /* HouseClass: wait for speech after a win */
    case 0x004f8777u: /* HouseClass: wait for speech after a loss */
    case 0x0052e07bu:
    case 0x0052e7d8u:
    case 0x0068577fu: /* Scenario: wait for speech before the score screen */
    case 0x00685f0bu:
    case 0x00686534u:
    case 0x00686683u:
        return 1;
    default:
        return 0;
    }
}

static void hle_idle_callback_0048d080(CPU *c) {
    if (is_audio_wait_site(mem_r32(c, c->esp))) ra2_thread_yield_throttled();
    g_orig_0048d080(c);
}

/* WWMouseClass software-cursor blit (gamemd 0x007b93f0, thiscall, ret 0xc).

 * Every path that paints the mouse shape ends here: WWMouseClass::Draw
 * (0x7b8a00), the save-background-and-draw slot (0x7b90c0) and ShowCursor
 * (0x7b9750). The function only reads WWMouseClass fields and draws the SHP
 * frame; the matching background restore (0x7b92d0, HideCursor 0x7b9930)
 * does not go through it, so skipping it hides the cursor without leaving
 * the saved background out of sync. In touch mode the blit is skipped; the
 * surrounding bookkeeping (cursor position, shape, hide count, saved
 * background) still runs in the original callers. */
static lifted_fn_t g_orig_007b93f0;

static int pointer_device_is_mouse(void) {
    return ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE;
}

static void hle_mouse_blit_007b93f0(CPU *c) {
    if (!pointer_device_is_mouse()) {
        c->eip = pop32(c);
        c->esp += 0xcu; /* callee pops 3 stack args */
        return;
    }
    g_orig_007b93f0(c);
}

static lifted_fn_t hle_override(uint32_t va) {
    switch (va) {
    case 0x00409ff0u: return hle_audio_shutdown_00409ff0;
    case 0x005cafc0u: return hle_cpu_mhz_005cafc0;
    default:          return NULL;
    }
}

void ra2_dispatch_init(void) {
    memset(ht_va, 0, sizeof(ht_va));
    memset(ht_fn, 0, sizeof(ht_fn));
    for (size_t i = 0; i < ra2_fn_table_count; i++) {
        uint32_t va = ra2_fn_table[i].va;
        uint32_t idx = hash_va(va);
        while (ht_va[idx] != 0 && ht_va[idx] != va) {
            idx = (idx + 1u) & HT_MASK;
        }
        ht_va[idx] = va;
        lifted_fn_t hle = hle_override(va);
        if (va == 0x007b93f0u) {
            g_orig_007b93f0 = ra2_fn_table[i].fn;
            hle = hle_mouse_blit_007b93f0;
        }
        if (va == 0x0048d080u) {
            g_orig_0048d080 = ra2_fn_table[i].fn;
            hle = hle_idle_callback_0048d080;
        }
        ht_fn[idx] = hle ? hle : ra2_fn_table[i].fn;
    }
}

void ra2_iat_populate_memory(CPU *c) {
    for (size_t i = 0; i < ra2_iat_table_count; i++) {
        uint32_t stub_va = 0x7F000000u + (uint32_t)(i * 4u);
        mem_w32(c, ra2_iat_table[i].va, stub_va);
    }
}

static inline lifted_fn_t lookup_fn(uint32_t va) {
    uint32_t idx = hash_va(va);
    while (ht_va[idx] != 0) {
        if (ht_va[idx] == va) return ht_fn[idx];
        idx = (idx + 1u) & HT_MASK;
    }
    return NULL;
}

int ra2_dispatch_has(uint32_t va) {
    return lookup_fn(va) != NULL;
}

static CPU *g_run_cpu = NULL;
void ra2_halt_set_cpu(CPU *c) { __atomic_store_n(&g_run_cpu, c, __ATOMIC_RELEASE); }

/* Read-only host diagnostic peek (ra2_aot.h). The 4 GB guest arena makes every
 * 32-bit VA addressable; memcpy keeps the unaligned little-endian read portable. */
uint32_t ra2_aot_peek_u32(uint32_t va) {
    CPU *c = __atomic_load_n(&g_run_cpu, __ATOMIC_ACQUIRE);
    uint32_t v = 0;
    if (!c || !c->mem || va > 0xFFFFFFFCu) return 0;
    memcpy(&v, c->mem + va, sizeof v);
    return v;
}

void ra2_halt(CPU *c, uint32_t code, const char *reason) {
    if (!c) c = g_run_cpu;
    if (c) { c->halted = 1; c->exit_code = code; }
    if (reason) {
        fprintf(stderr, "[HALT] %s (code=0x%08x, calls=%llu, iat=%llu)\n",
                reason, code,
                c ? (unsigned long long)c->call_count : 0ULL,
                c ? (unsigned long long)c->iat_count : 0ULL);
    }
    ra2_halt_is_fatal = 0;
    ra2_halt_common(c);
}

int ra2_halt_is_fatal = 0;

/* Fatal guest error (unmapped target, cold opcode, unimplemented import...).
 * Ends ra2_aot_run() with RA2_AOT_ERR_GUEST_FATAL instead of exiting. */
void ra2_halt_fatal_error(CPU *c, uint32_t code, const char *reason) {
    if (!c) c = g_run_cpu;
    if (c) { c->halted = 1; c->exit_code = code; }
    if (reason) {
        fprintf(stderr, "[HALT] %s (code=0x%08x, calls=%llu, iat=%llu)\n",
                reason, code,
                c ? (unsigned long long)c->call_count : 0ULL,
                c ? (unsigned long long)c->iat_count : 0ULL);
    }
    ra2_halt_is_fatal = 1;
    ra2_halt_common(c);
}

/* Return to ra2_aot_run(). If the halt happened on a guest coroutine stack or
 * the scheduler stack, first switch back to the host stack, then longjmp. */
static void ra2_halt_common(CPU *c) {
    (void)c;
    if (ra2_threads_off_host_stack()) {
        ra2_threads_switch_to_host();
        /* not reached */
    }
    if (ra2_halt_jmp_valid) {
        longjmp(ra2_halt_jmp, 1);
    }
    /* No run in progress: nothing to return to; leave the halt flag set. */
}


static void dump_bytes(const CPU *c, uint32_t va) {
    fprintf(stderr, "  bytes @ 0x%08x:", va);
    for (int i = 0; i < 16; i++) {
        fprintf(stderr, " %02x", c->mem[va + (uint32_t)i]);
    }
    fprintf(stderr, "\n");
    fprintf(stderr, "  regs: eax=%08x ecx=%08x edx=%08x ebx=%08x esp=%08x ebp=%08x esi=%08x edi=%08x\n",
            c->eax, c->ecx, c->edx, c->ebx, c->esp, c->ebp, c->esi, c->edi);
}

void ra2_divide_by_zero(CPU *c, const char *op) {
    /* Lifted code does not track the exact instruction; eip is the last
     * dispatched entry or return address. */
    fprintf(stderr, "[DIV0] integer divide by zero in %s: last eip=0x%08x tid=0x%x\n",
            op, c->eip, ra2_thread_current_tid());
    fprintf(stderr, "  regs: eax=%08x ecx=%08x edx=%08x ebx=%08x esp=%08x ebp=%08x esi=%08x edi=%08x\n",
            c->eax, c->ecx, c->edx, c->ebx, c->esp, c->ebp, c->esi, c->edi);
    ra2_halt_fatal_error(c, RA2_STATUS_INT_DIVIDE_BY_ZERO, "integer divide by zero");
}

/* Lifted libraries compiled before ra2_divide_by_zero existed only set the
 * halt flag. Turn that into the same fatal error at the next runtime entry. */
static void ra2_check_halted(CPU *c) {
    if (c->exit_code == RA2_STATUS_INT_DIVIDE_BY_ZERO && ra2_halt_jmp_valid)
        ra2_divide_by_zero(c, "prebuilt lifted code");
}

static void ra2_dispatch_loop(CPU *c, uint32_t target_va, int is_jmp) {
    for (;;) {
        /* Bypass htesport.dll SSE2 cosmetic FPS counter (pusha; call 0x1001dbf0; popa) */
        if (target_va == 0x1001dbf0u) { c->eip = pop32(c); return; }
        if (c->halted) { ra2_check_halted(c); return; }
        c->call_count++;
        /* Guest code that runs long without an IAT call still sees a stop. */
        if ((c->call_count & 0xFFu) == 0u) ra2_aot_check_stop();

        /* Synthetic IAT stub (from indirect call/jmp via cached [iat_slot]) */
        if (target_va >= 0x7F000000u && target_va < 0x7F010000u) {
            uint32_t idx = (target_va - 0x7F000000u) >> 2;
            win32_call_iat_index(c, idx);
            return;
        }
        /* Synthetic COM HLE method thunk */
        if (target_va >= 0x7F100000u && target_va < 0x7F110000u) {
            com_hle_call(c, target_va);
            return;
        }
        /* Synthetic GetProcAddress stub */
        if (target_va >= 0x7E000000u && target_va < 0x7E010000u) {
            win32_call_proc_stub(c, target_va);
            return;
        }

        lifted_fn_t fn = lookup_fn(target_va);
        if (!fn) {
            uint32_t ret_va = mem_r32(c, c->esp);
            if (is_jmp) {
                fprintf(stderr, "[UNMAPPED JMP] target=0x%08x top_of_stack=0x%08x\n", target_va, ret_va);
                dump_bytes(c, target_va);
                ra2_halt_fatal_error(c, 0xDEAD0003u, "unmapped jmp target");
            } else {
                fprintf(stderr, "[UNMAPPED CALL] target=0x%08x caller_ret=0x%08x\n", target_va, ret_va);
                dump_bytes(c, target_va);
                ra2_halt_fatal_error(c, 0xDEAD0002u, "unmapped call target");
            }
            return;
        }
        c->eip = target_va;
        c->has_tail = 0u;
        fn(c);
        if (!c->has_tail || c->halted) {
            if (c->halted) ra2_check_halted(c);
            return;
        }
        target_va = c->tail_va;
        c->has_tail = 0u;
        is_jmp = 1;
    }
}

void ra2_dispatch_call(CPU *c, uint32_t target_va) {
    ra2_dispatch_loop(c, target_va, 0);
}

void ra2_dispatch_jmp(CPU *c, uint32_t target_va) {
    ra2_dispatch_loop(c, target_va, 1);
}

void ra2_call_iat(CPU *c, uint32_t iat_slot_va) {
    if (c->halted) { ra2_check_halted(c); return; }
    win32_call_iat_slot(c, iat_slot_va);
}

void ra2_exec_cold(CPU *c, uint32_t insn_va) {
    /* Fast-path common redundant DS: (0x3E) prefix instructions */
    uint8_t b0 = c->mem[insn_va], b1 = c->mem[insn_va + 1u];
    if (b0 == 0x3Eu && b1 == 0xA1u) {
        c->eax = mem_r32(c, mem_r32(c, insn_va + 2u));
        return;
    }
    if (b0 == 0x3Eu && b1 == 0xA3u) {
        mem_w32(c, mem_r32(c, insn_va + 2u), c->eax);
        return;
    }
    if (b0 == 0x3Eu && (b1 == 0x8Bu || b1 == 0x89u)) {
        uint8_t modrm = c->mem[insn_va + 2u];
        if ((modrm & 0xC7u) == 0x05u) {
            uint32_t addr = mem_r32(c, insn_va + 3u);
            uint32_t *regs[8] = { &c->eax, &c->ecx, &c->edx, &c->ebx, &c->esp, &c->ebp, &c->esi, &c->edi };
            uint8_t r = (modrm >> 3) & 7u;
            if (b1 == 0x8Bu) *regs[r] = mem_r32(c, addr);
            else mem_w32(c, addr, *regs[r]);
            return;
        }
    }
    fprintf(stderr, "[COLD OPCODE] unlifted insn @ 0x%08x\n", insn_va);
    dump_bytes(c, insn_va);
    ra2_halt_fatal_error(c, 0xDEAD0001u, "unlifted cold opcode");
}
