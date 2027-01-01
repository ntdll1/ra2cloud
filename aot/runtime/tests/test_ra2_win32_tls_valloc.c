#define _GNU_SOURCE
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"
#include "guest_threads.h"
#include "ra2_aot.h"
#include "ra2_aot_internal.h"
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;

void ra2_dispatch_init(void);
void ra2_iat_populate_memory(CPU *c);

static uint32_t g_worker_tls_arr = 0u;
static uint32_t g_worker_tls_blk0 = 0u;
static uint32_t g_worker_tls_blk1 = 0u;
static uint8_t  g_worker_tls_b0f = 0u;
static uint32_t g_worker_tls_zfill_word = 0xFFFFFFFFu;

static void fake_worker_tls_entry_00500200(CPU *c) {
    uint32_t arr = mem_r32(c, c->fs_base + 0x2Cu);
    uint32_t blk0 = arr ? mem_r32(c, arr + 0u) : 0u;
    uint32_t blk1 = arr ? mem_r32(c, arr + 4u) : 0u;
    g_worker_tls_arr = arr;
    g_worker_tls_blk0 = blk0;
    g_worker_tls_blk1 = blk1;
    if (blk0) {
        g_worker_tls_b0f = mem_r8(c, blk0 + 0x0Fu);
        g_worker_tls_zfill_word = mem_r32(c, blk0 + 0x98u);
        mem_w32(c, blk0 + 0x08u, 0xCAFEBABEu);
        mem_w32(c, blk0 + 0x0Cu, 0x11223344u);
    }
    if (blk1) {
        mem_w32(c, blk1 + 0x00u, 0x55667788u);
    }
    c->eax = 0u;
    c->eip = pop32(c);
    c->esp += 4u;
}

const ra2_fn_entry_t ra2_fn_table[] = {
    { 0x00500200u, fake_worker_tls_entry_00500200 },
};
const size_t ra2_fn_table_count = sizeof(ra2_fn_table) / sizeof(ra2_fn_table[0]);

int main(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (arena == MAP_FAILED) {
        perror("mmap 4GB arena");
        return 2;
    }

    CPU cpu;
    int fail = 0;
    memset(&cpu, 0, sizeof(cpu));
    cpu.mem = arena;
    cpu.esp = 0x0018FFF0u;
    cpu.fs_base = 0x7FF00000u;

    /* 1. Synthesize PE IMAGE_DIRECTORY_ENTRY_TLS (DataDirectory[9]) for both
     * 0x00400000 (_tls_index = 1) and 0x10000000 (HTEsport.dll, _tls_index = 0,
     * 0x98-byte raw template + 0x20-byte SizeOfZeroFill, +0x0F = 0x80) and verify
     * main-thread + worker-thread static TLS isolation with zero-page untouched. */
    mem_w16(&cpu, 0x00400000u, 0x5A4Du);
    mem_w32(&cpu, 0x0040003Cu, 0x80u);
    mem_w32(&cpu, 0x00400080u, 0x00004550u);
    mem_w16(&cpu, 0x00400080u + 24u, 0x010Bu);
    mem_w32(&cpu, 0x00400080u + 24u + 92u, 16u);
    mem_w32(&cpu, 0x00400080u + 24u + 96u + 9u * 8u, 0x00002000u);
    mem_w32(&cpu, 0x00400080u + 24u + 96u + 9u * 8u + 4u, 0x18u);
    mem_w32(&cpu, 0x00402000u + 0u,  0x00402100u);
    mem_w32(&cpu, 0x00402000u + 4u,  0x00402110u);
    mem_w32(&cpu, 0x00402000u + 8u,  0x00402200u);
    mem_w32(&cpu, 0x00402000u + 16u, 0u);
    mem_w32(&cpu, 0x00402200u, 1u);
    mem_w32(&cpu, 0x00402100u, 0xA5A55A5Au);

    mem_w16(&cpu, 0x10000000u, 0x5A4Du);
    mem_w32(&cpu, 0x1000003Cu, 0x80u);
    mem_w32(&cpu, 0x10000080u, 0x00004550u);
    mem_w16(&cpu, 0x10000080u + 24u, 0x010Bu);
    mem_w32(&cpu, 0x10000080u + 24u + 92u, 16u);
    mem_w32(&cpu, 0x10000080u + 24u + 96u + 9u * 8u, 0x00087BC0u);
    mem_w32(&cpu, 0x10000080u + 24u + 96u + 9u * 8u + 4u, 0x18u);
    mem_w32(&cpu, 0x10087BC0u + 0u,  0x1008A348u);
    mem_w32(&cpu, 0x10087BC0u + 4u,  0x1008A3E0u);
    mem_w32(&cpu, 0x10087BC0u + 8u,  0x10090CB0u);
    mem_w32(&cpu, 0x10087BC0u + 16u, 0x20u); /* SizeOfZeroFill */
    mem_w32(&cpu, 0x10090CB0u, 0u);
    mem_w8(&cpu,  0x1008A348u + 0x0Fu, 0x80u);

    /* Poison the zero-fill tail in TEB before init to confirm SizeOfZeroFill clears it. */
    memset(arena + cpu.fs_base + 0x1100u, 0xCC, 0x200u);

    ra2_tls_init_thread_static(&cpu, cpu.fs_base);
    ra2_dispatch_init();
    ra2_iat_populate_memory(&cpu);
    win32_init(&cpu, "gamemd-spawn.exe -SPAWN", "C:\\HTRA2Game\\gamemd-spawn.exe");
    ra2_halt_set_cpu(&cpu);

    uint32_t main_tls_arr  = mem_r32(&cpu, cpu.fs_base + 0x2Cu);
    uint32_t main_tls_blk0 = main_tls_arr ? mem_r32(&cpu, main_tls_arr + 0u) : 0u;
    uint32_t main_tls_blk1 = main_tls_arr ? mem_r32(&cpu, main_tls_arr + 4u) : 0u;
    if (main_tls_arr != 0x7FF01000u || main_tls_blk0 == 0u || main_tls_blk1 == 0u ||
        main_tls_blk0 == main_tls_blk1) {
        fail |= 0x001;
    }
    if (mem_r8(&cpu, main_tls_blk0 + 0x0Fu) != 0x80u) fail |= 0x002;
    if (mem_r32(&cpu, main_tls_blk0 + 0x98u) != 0u) fail |= 0x004;
    if (mem_r32(&cpu, main_tls_blk1 + 0x00u) != 0xA5A55A5Au) fail |= 0x008;

    /* Mutating main-thread static TLS must never touch guest zero page 0x00000000. */
    mem_w8(&cpu, main_tls_blk0 + 0x08u, 1u);
    mem_w32(&cpu, main_tls_blk0 + 0x0Cu, 0x77777777u);
    for (uint32_t off = 0u; off < 0x100u; off += 4u) {
        if (mem_r32(&cpu, off) != 0u) fail |= 0x010;
    }

    uint32_t th = ra2_thread_create(&cpu, 0u, 0x00500200u, 0u, 0u, 0u);
    if (!th) fail |= 0x020;
    ra2_thread_sleep(1u);
    if (g_worker_tls_arr == 0u || g_worker_tls_arr == main_tls_arr) fail |= 0x040;
    if (g_worker_tls_blk0 == 0u || g_worker_tls_blk0 == main_tls_blk0) fail |= 0x080;
    if (g_worker_tls_blk1 == 0u || g_worker_tls_blk1 == main_tls_blk1) fail |= 0x100;
    if (g_worker_tls_b0f != 0x80u || g_worker_tls_zfill_word != 0u) fail |= 0x200;
    if (mem_r8(&cpu, main_tls_blk0 + 0x08u) != 1u ||
        mem_r32(&cpu, main_tls_blk0 + 0x0Cu) != 0x77777777u ||
        mem_r32(&cpu, main_tls_blk1 + 0x00u) != 0xA5A55A5Au) {
        fail |= 0x400;
    }
    for (uint32_t off = 0u; off < 0x100u; off += 4u) {
        if (mem_r32(&cpu, off) != 0u) fail |= 0x800;
    }

    /* 2. Verify Win32 VirtualAlloc / VirtualFree(MEM_DECOMMIT) semantics used by
     * MSVC6 SBH (__sbh_alloc_new_region @ 0x007cfe1c, __sbh_alloc_new_group @
     * 0x007cfecd, __sbh_free_block @ 0x007cfa41, __sbh_decommit_pages @ 0x007d02e2). */
    uint32_t esp0 = cpu.esp;
    push32(&cpu, 0x04u);      /* PAGE_READWRITE */
    push32(&cpu, 0x2000u);    /* MEM_RESERVE */
    push32(&cpu, 0x100000u);  /* 1 MB SBH region */
    push32(&cpu, 0u);
    push32(&cpu, 0x007CFE98u);
    ra2_call_iat(&cpu, 0x007E1294u); /* KERNEL32.dll!VirtualAlloc */
    uint32_t region_base = cpu.eax;
    if (region_base != 0x50000000u || cpu.esp != esp0) fail |= 0x1000;

    /* Commit group 0 (0x50000000..0x50007fff) and group 11 (0x50058000..0x5005ffff). */
    push32(&cpu, 0x04u);
    push32(&cpu, 0x1000u);    /* MEM_COMMIT */
    push32(&cpu, 0x8000u);
    push32(&cpu, region_base + 0x00000u);
    push32(&cpu, 0x007CFF24u);
    ra2_call_iat(&cpu, 0x007E1294u);
    if (cpu.eax != region_base || cpu.esp != esp0) fail |= 0x2000;

    push32(&cpu, 0x04u);
    push32(&cpu, 0x1000u);    /* MEM_COMMIT */
    push32(&cpu, 0x8000u);
    push32(&cpu, region_base + 0x58000u);
    push32(&cpu, 0x007CFF24u);
    ra2_call_iat(&cpu, 0x007E1294u);
    if (cpu.eax != region_base + 0x58000u || cpu.esp != esp0) fail |= 0x4000;

    mem_w32(&cpu, region_base + 0x00100u, 0x12345678u);
    mem_w32(&cpu, region_base + 0x57FFCu, 0xCAFE1111u);
    mem_w32(&cpu, region_base + 0x58000u, 0xDEADBEEFu);
    mem_w32(&cpu, region_base + 0x5EC10u, 0x007E4EECu);
    mem_w32(&cpu, region_base + 0x5FFFCu, 0xABCD9876u);
    mem_w32(&cpu, region_base + 0x60000u, 0xCAFE2222u);

    /* Decommit group 11 (0x8000 bytes) via VirtualFree(MEM_DECOMMIT = 0x4000). */
    push32(&cpu, 0x4000u);
    push32(&cpu, 0x8000u);
    push32(&cpu, region_base + 0x58000u);
    push32(&cpu, 0x007CFA41u);
    ra2_call_iat(&cpu, 0x007E1290u); /* KERNEL32.dll!VirtualFree */
    if (cpu.eax != 1u || cpu.esp != esp0) fail |= 0x8000;

    /* Recommit group 11 via VirtualAlloc(MEM_COMMIT) and verify zeroed pages
     * inside [0x58000, 0x60000) while adjacent pages stay intact. */
    push32(&cpu, 0x04u);
    push32(&cpu, 0x1000u);
    push32(&cpu, 0x8000u);
    push32(&cpu, region_base + 0x58000u);
    push32(&cpu, 0x007CFF24u);
    ra2_call_iat(&cpu, 0x007E1294u);
    if (cpu.eax != region_base + 0x58000u || cpu.esp != esp0) fail |= 0x10000;

    if (mem_r32(&cpu, region_base + 0x58000u) != 0u ||
        mem_r32(&cpu, region_base + 0x5EC10u) != 0u ||
        mem_r32(&cpu, region_base + 0x5FFFCu) != 0u) {
        fail |= 0x20000;
    }
    if (mem_r32(&cpu, region_base + 0x00100u) != 0x12345678u ||
        mem_r32(&cpu, region_base + 0x57FFCu) != 0xCAFE1111u ||
        mem_r32(&cpu, region_base + 0x60000u) != 0xCAFE2222u) {
        fail |= 0x40000;
    }

    /* 3. Oversized VirtualAlloc must fail cleanly instead of colliding with
     * guest worker thread stacks starting at 0x70000000. */
    push32(&cpu, 0x04u);
    push32(&cpu, 0x3000u);
    push32(&cpu, 0x25000000u);
    push32(&cpu, 0u);
    push32(&cpu, 0x007CFE98u);
    ra2_call_iat(&cpu, 0x007E1294u);
    if (cpu.eax != 0u || cpu.esp != esp0) fail |= 0x80000;

    push32(&cpu, 0x04u);
    push32(&cpu, 0x1000u);
    push32(&cpu, 0x1000u);
    push32(&cpu, 0x00000000u);
    push32(&cpu, 0x007CFE98u);
    ra2_call_iat(&cpu, 0x007E1294u);
    if (cpu.eax != 0x50100000u || cpu.esp != esp0) fail |= 0x100000;

    munmap(arena, (size_t)1ULL << 32);

    if (fail != 0) {
        fprintf(stderr, "WIN32 TLS/VALLOC TEST FAILED: mask=0x%x\n", fail);
        return 1;
    }
    printf("WIN32 TLS/VALLOC TEST PASSED\n");
    return 0;
}
