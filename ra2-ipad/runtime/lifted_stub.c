#include "cpu_state.h"
#include <stddef.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;

/*
 * Fallback symbol table when lifted/libra2_lifted.a has not been generated yet
 * (e.g. clean machine without HTRA2Game assets). Allows linking ra2_aot_runner
 * and running --smoke across x86_64 and qemu-aarch64.
 */
const ra2_fn_entry_t ra2_fn_table[] = {
    { 0u, NULL }
};
const size_t ra2_fn_table_count = 0u;
