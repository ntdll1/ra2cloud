#define _GNU_SOURCE
/* Unit test for the USER32 MapVirtualKeyA and ToAscii shims. No game files. */
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define IAT_TOASCII        0x007e13e4u
#define IAT_MAPVIRTUALKEYA 0x007e13e8u
#define IAT_GETKEYNAMETEXTA 0x007e1454u
#define NAME_VA  0x00010300u
#define STATE_VA 0x00010000u
#define OUT_VA   0x00010200u
#define STACK_VA 0x00080000u

static CPU cpu;

static uint32_t call_iat(uint32_t slot, int n, const uint32_t *args) {
    uint32_t sp = cpu.esp;
    for (int i = n - 1; i >= 0; --i) push32(&cpu, args[i]);
    push32(&cpu, 0x12345678u);
    win32_call_iat_slot(&cpu, slot);
    assert(!cpu.halted);
    assert(cpu.eip == 0x12345678u && cpu.esp == sp);
    return cpu.eax;
}

static uint32_t mapvk(uint32_t code, uint32_t type) {
    uint32_t a[2] = { code, type };
    return call_iat(IAT_MAPVIRTUALKEYA, 2, a);
}

enum { SHIFT = 1, CTRL = 2, ALT = 4, CAPS = 8 };

/* Returns the translated character, or -1 when ToAscii returns 0. */
static int toascii(uint32_t vk, int mods) {
    memset(cpu.mem + STATE_VA, 0, 256);
    if (mods & SHIFT) mem_w8(&cpu, STATE_VA + 0x10u, 0x80);
    if (mods & CTRL)  mem_w8(&cpu, STATE_VA + 0x11u, 0x80);
    if (mods & ALT)   mem_w8(&cpu, STATE_VA + 0x12u, 0x80);
    if (mods & CAPS)  mem_w8(&cpu, STATE_VA + 0x14u, 0x01);
    mem_w32(&cpu, OUT_VA, 0xAAAA5555u);
    uint32_t a[5] = { vk, mapvk(vk, 0), STATE_VA, OUT_VA, 0 };
    uint32_t r = call_iat(IAT_TOASCII, 5, a);
    assert(mem_r16(&cpu, OUT_VA + 2u) == 0xAAAAu); /* writes one WORD only */
    if (r == 0) {
        assert(mem_r16(&cpu, OUT_VA) == 0x5555u);
        return -1;
    }
    assert(r == 1u);
    return mem_r16(&cpu, OUT_VA);
}

static const char *keyname(uint32_t lp, uint32_t size) {
    memset(cpu.mem + NAME_VA, 0xcc, 64);
    uint32_t a[3] = { lp, NAME_VA, size };
    uint32_t n = call_iat(IAT_GETKEYNAMETEXTA, 3, a);
    const char *s = (const char *)(cpu.mem + NAME_VA);
    assert(strlen(s) == n);
    return s;
}

int main(void) {
    uint8_t *mem = calloc(1, 0x00100000u);
    assert(mem != NULL);
    cpu.mem = mem;
    cpu.esp = STACK_VA;
    ra2_dispatch_init();

    /* MapVirtualKeyA */
    assert(mapvk('A', 0) == 0x1e);
    assert(mapvk('H', 0) == 0x23);
    assert(mapvk(0x0d, 0) == 0x1c);
    assert(mapvk(0x10, 0) == 0x2a);
    assert(mapvk(0x11, 0) == 0x1d);
    assert(mapvk(0x12, 0) == 0x38);
    assert(mapvk(0x60, 0) == mapvk(0x2d, 0));
    assert(mapvk(0xa3, 0) == 0x1d);
    assert(mapvk(0xa3, 4) == 0xe01d);
    assert(mapvk(0x26, 4) == 0x48);
    assert(mapvk(0x13, 4) == 0xe11d);
    assert(mapvk(0x1e, 1) == 'A');
    assert(mapvk(0x2a, 1) == 0x10 && mapvk(0x36, 1) == 0x10);
    assert(mapvk(0x2a, 3) == 0xa0 && mapvk(0x36, 3) == 0xa1);
    assert(mapvk(0x52, 1) == 0x2d);
    assert(mapvk(0xe01d, 3) == 0xa3 && mapvk(0xe01d, 1) == 0x11);
    assert(mapvk(0xe11d, 3) == 0x13);
    assert(mapvk(0x11d, 3) == 0 && mapvk(0xe036, 3) == 0);
    assert(mapvk('A', 2) == 'A');
    assert(mapvk('1', 2) == '1');
    assert(mapvk(0xba, 2) == ';');
    assert(mapvk(0x70, 2) == 0);
    assert(mapvk(0, 0) == 0 && mapvk(0x141, 0) == 0 && mapvk('A', 9) == 0);
    for (uint32_t vk = 'A'; vk <= 'Z'; vk++) assert(mapvk(mapvk(vk, 0), 1) == vk);
    for (uint32_t vk = '0'; vk <= '9'; vk++) assert(mapvk(mapvk(vk, 0), 1) == vk);

    /* ToAscii */
    assert(toascii('A', 0) == 'a');
    assert(toascii('A', SHIFT) == 'A');
    assert(toascii('A', CAPS) == 'A');
    assert(toascii('A', CAPS | SHIFT) == 'a');
    assert(toascii('A', ALT) == 'a');
    assert(toascii('A', ALT | SHIFT) == 'A');
    assert(toascii('A', CTRL) == 0x01);
    assert(toascii('A', CTRL | SHIFT) == 0x01);
    assert(toascii('A', CTRL | ALT | SHIFT) == -1);
    assert(toascii('1', 0) == '1' && toascii('1', SHIFT) == '!' && toascii('0', SHIFT) == ')');
    assert(toascii('1', CAPS) == '1');
    assert(toascii('4', CTRL) == -1 && toascii('4', CTRL | SHIFT) == -1);
    assert(toascii('2', CTRL) == -1 && toascii('2', CTRL | SHIFT) == 0x00);
    assert(toascii('6', CTRL | SHIFT) == 0x1e);
    assert(toascii(0x0d, 0) == '\r' && toascii(0x0d, CTRL) == '\n');
    assert(toascii(0x0d, CTRL | SHIFT) == -1);
    assert(toascii(0x08, 0) == 0x08 && toascii(0x08, CTRL) == 0x7f);
    assert(toascii(0x09, 0) == '\t' && toascii(0x09, CTRL) == -1);
    assert(toascii(0x1b, 0) == 0x1b);
    assert(toascii(0x20, 0) == ' ' && toascii(0x20, SHIFT) == ' ' && toascii(0x20, CTRL) == ' ');
    assert(toascii(0xdc, 0) == '\\' && toascii(0xdc, SHIFT) == '|' && toascii(0xdc, CTRL) == 0x1c);
    assert(toascii(0xdb, CTRL) == 0x1b && toascii(0xdd, CTRL) == 0x1d);
    assert(toascii(0xbd, CTRL | SHIFT) == 0x1f);
    assert(toascii(0xde, SHIFT) == '"' && toascii(0xc0, CTRL) == -1);
    assert(toascii(0x65, 0) == '5' && toascii(0x6b, 0) == '+');
    assert(toascii(0x70, 0) == -1 && toascii(0x25, 0) == -1 && toascii(0x10, 0) == -1);
    assert(toascii(0x141, SHIFT) == -1);

    uint32_t no_state[5] = { 'A', 0x1e, 0, OUT_VA, 0 };
    assert(call_iat(IAT_TOASCII, 5, no_state) == 0u);
    uint32_t key_up[5] = { 'A', 0x801e, STATE_VA, OUT_VA, 0 };
    assert(call_iat(IAT_TOASCII, 5, key_up) == 0u);

    /* GetKeyNameTextA, called the way game 0x61ef70 does. */
    assert(strcmp(keyname((mapvk('H', 0) << 16) | 0x2000001u, 32), "H") == 0);
    assert(strcmp(keyname((mapvk(0x10, 0) << 16) | 0x2000001u, 32), "Shift") == 0);
    assert(strcmp(keyname((mapvk(0x11, 0) << 16) | 0x2000001u, 32), "Ctrl") == 0);
    assert(strcmp(keyname((mapvk(0x12, 0) << 16) | 0x2000001u, 32), "Alt") == 0);
    assert(strcmp(keyname((mapvk(0x7b, 0) << 16) | 0x2000001u, 32), "F12") == 0);
    assert(strcmp(keyname(0x1c << 16, 32), "Enter") == 0);
    assert(strcmp(keyname(0x02 << 16, 32), "1") == 0);
    assert(strcmp(keyname(0x00370000u, 32), "Num *") == 0);
    assert(strcmp(keyname(0x01370000u, 32), "Prnt Scrn") == 0);
    assert(strcmp(keyname(0xe1370000u, 32), "Prnt Scrn") == 0);
    assert(strcmp(keyname(0x00450000u, 32), "Pause") == 0);
    assert(strcmp(keyname(0x01450000u, 32), "Num Lock") == 0);
    assert(strcmp(keyname(0x01460000u, 32), "Break") == 0);
    assert(strcmp(keyname(0x01480000u, 32), "Up") == 0);
    assert(strcmp(keyname(0x011d0000u, 32), "Right Ctrl") == 0);
    assert(strcmp(keyname(0x031d0000u, 32), "Ctrl") == 0);
    assert(strcmp(keyname(0x02360000u, 32), "Shift") == 0);
    assert(strcmp(keyname(0x1d << 16, 4), "Ctr") == 0);
    assert(strcmp(keyname(0x1d << 16, 0), "") == 0);
    assert(strcmp(keyname(0x2000001u, 32), "") == 0);
    for (uint32_t i = 0; i < 512u; i++) keyname(i << 16, 32);

    free(mem);
    printf("KEYBOARD TEST PASSED\n");
    return 0;
}
