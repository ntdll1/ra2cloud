#include "ra2_log.h"
#include "com_hle.h"
#include "mem.h"
#include "blowfish.h"
#include "win32_shim.h"
#include "guest_threads.h"
#include "ra2_aot_internal.h"
#include "../ipad/ra2_hal.h"
#include <stdio.h>
#include <string.h>

/* Guest VA range for COM method thunks: 0x7F100000 + method_id * 4 */
#define COM_THUNK_BASE 0x7F100000u

/* Guest static memory for vtables & COM headers: 0x7D020000..0x7D07FFFF */
static uint32_t g_com_mem_ptr = 0x7D020000u;

static uint32_t com_alloc_meta(CPU *c, uint32_t sz) {
    uint32_t va = g_com_mem_ptr;
    g_com_mem_ptr = (va + sz + 15u) & ~15u;
    memset(c->mem + va, 0, sz);
    return va;
}

/* Guest COM object header (16 bytes):
 *   +0: vtbl_va
 *   +4: type_id
 *   +8: obj_idx
 *  +12: refcount
 */
enum {
    COM_TYPE_BLOWFISH = 1,
    COM_TYPE_DDRAW    = 2,
    COM_TYPE_DDSURF   = 3,
    COM_TYPE_DDPAL    = 4,
    COM_TYPE_DDCLIP   = 5,
    COM_TYPE_DSOUND   = 6,
    COM_TYPE_DSBUF    = 7,
};

/* Method IDs */
enum {
    /* Shared IUnknown */
    M_UNK_QI = 1,
    M_UNK_ADDREF,
    M_UNK_RELEASE,

    /* IBlowfish */
    M_BF_SUBMIT_KEY = 10,
    M_BF_BLOCK_SIZE,
    M_BF_KEY_LENGTH,
    M_BF_ENCRYPT,
    M_BF_DECRYPT,

    /* IDirectDraw */
    M_DD_COMPACT = 20,
    M_DD_CREATE_CLIPPER,
    M_DD_CREATE_PALETTE,
    M_DD_CREATE_SURFACE,
    M_DD_DUPLICATE_SURFACE,
    M_DD_ENUM_DISPLAY_MODES,
    M_DD_ENUM_SURFACES,
    M_DD_FLIP_TO_GDI,
    M_DD_GET_CAPS,
    M_DD_GET_DISPLAY_MODE,
    M_DD_GET_FOURCC,
    M_DD_GET_GDI_SURFACE,
    M_DD_GET_MONITOR_FREQ,
    M_DD_GET_SCAN_LINE,
    M_DD_GET_VBLANK,
    M_DD_INITIALIZE,
    M_DD_RESTORE_DISPLAY_MODE,
    M_DD_SET_COOP_LEVEL,
    M_DD_SET_DISPLAY_MODE,
    M_DD_WAIT_VBLANK,
    M_DD_GET_AVAIL_VIDMEM,

    /* IDirectDrawSurface */
    M_DDS_ADD_ATTACHED = 50,
    M_DDS_ADD_OVERLAY_DIRTY,
    M_DDS_BLT,
    M_DDS_BLT_BATCH,
    M_DDS_BLT_FAST,
    M_DDS_DEL_ATTACHED,
    M_DDS_ENUM_ATTACHED,
    M_DDS_ENUM_OVERLAY,
    M_DDS_FLIP,
    M_DDS_GET_ATTACHED,
    M_DDS_GET_BLT_STATUS,
    M_DDS_GET_CAPS,
    M_DDS_GET_CLIPPER,
    M_DDS_GET_COLORKEY,
    M_DDS_GET_DC,
    M_DDS_GET_FLIP_STATUS,
    M_DDS_GET_OVERLAY_POS,
    M_DDS_GET_PALETTE,
    M_DDS_GET_PIXEL_FORMAT,
    M_DDS_GET_SURFACE_DESC,
    M_DDS_INITIALIZE,
    M_DDS_IS_LOST,
    M_DDS_LOCK,
    M_DDS_RELEASE_DC,
    M_DDS_RESTORE,
    M_DDS_SET_CLIPPER,
    M_DDS_SET_COLORKEY,
    M_DDS_SET_OVERLAY_POS,
    M_DDS_SET_PALETTE,
    M_DDS_UNLOCK,
    M_DDS_UPDATE_OVERLAY,
    M_DDS_UPDATE_OVERLAY_DISP,
    M_DDS_UPDATE_OVERLAY_Z,

    /* IDirectDrawPalette */
    M_DDP_GET_CAPS = 90,
    M_DDP_GET_ENTRIES,
    M_DDP_INITIALIZE,
    M_DDP_SET_ENTRIES,

    /* IDirectDrawClipper */
    M_DDC_GET_CLIP_LIST = 100,
    M_DDC_GET_HWND,
    M_DDC_INITIALIZE,
    M_DDC_IS_CHANGED,
    M_DDC_SET_CLIP_LIST,
    M_DDC_SET_HWND,

    /* IDirectSound */
    M_DS_CREATE_BUF = 110,
    M_DS_GET_CAPS,
    M_DS_DUPLICATE_BUF,
    M_DS_SET_COOP_LEVEL,
    M_DS_COMPACT,
    M_DS_GET_SPEAKER,
    M_DS_SET_SPEAKER,
    M_DS_INITIALIZE,

    /* IDirectSoundBuffer */
    M_DSB_GET_CAPS = 120,
    M_DSB_GET_CUR_POS,
    M_DSB_GET_FORMAT,
    M_DSB_GET_VOLUME,
    M_DSB_GET_PAN,
    M_DSB_GET_FREQ,
    M_DSB_GET_STATUS,
    M_DSB_INITIALIZE,
    M_DSB_LOCK,
    M_DSB_PLAY,
    M_DSB_SET_CUR_POS,
    M_DSB_SET_FORMAT,
    M_DSB_SET_VOLUME,
    M_DSB_SET_PAN,
    M_DSB_SET_FREQ,
    M_DSB_STOP,
    M_DSB_UNLOCK,
    M_DSB_RESTORE,
};

/* Cached guest vtable VAs */
static uint32_t g_vtbl_bf = 0;
static uint32_t g_vtbl_dd = 0;
static uint32_t g_vtbl_dds = 0;
static uint32_t g_vtbl_ddp = 0;
static uint32_t g_vtbl_ddc = 0;
static uint32_t g_vtbl_ds = 0;
static uint32_t g_vtbl_dsb = 0;

/* Object pools */
#define MAX_BF_OBJS 16
static ra2_blowfish_t g_bf_objs[MAX_BF_OBJS];
static uint32_t g_bf_count = 0;

#define MAX_DDS_OBJS 64
typedef struct {
    int used;
    int is_primary;
    uint32_t width, height, bpp, pitch;
    uint32_t shadow_va;
    uint32_t attached_va; /* backbuffer COM obj VA if primary+flip */
} dds_obj_t;
static dds_obj_t g_dds_objs[MAX_DDS_OBJS];

#define MAX_DSB_OBJS 64
typedef struct {
    int used;
    int is_primary;
    ra2_audio_buf_t hal_handle;
    uint32_t buffer_bytes;
    uint32_t shadow_va;
    uint32_t sample_rate;
    uint16_t channels;
    uint16_t bits;
    int32_t  volume;
    int32_t  pan;
    uint32_t lock_offset;
    uint32_t lock_bytes1;
    uint32_t lock_bytes2;
    uint32_t shadow_cap;
} dsb_obj_t;
static dsb_obj_t g_dsb_objs[MAX_DSB_OBJS];

/* Stats */
static uint64_t g_bf_keys = 0, g_bf_dec_blocks = 0, g_bf_enc_blocks = 0;
static int g_bf_log_next = 0;
static uint64_t g_dd_calls = 0, g_dds_locks = 0, g_dds_presents = 0, g_dds_dirty_marks = 0;
static int g_primary_dirty = 0;
static uint32_t g_primary_dirty_idx = 0;
static uint64_t g_last_present_ms = 0;
static uint64_t g_ds_calls = 0, g_dsb_locks = 0;

static uint32_t dd_mode_w = 800, dd_mode_h = 600, dd_mode_bpp = 16;

static inline uint32_t arg(const CPU *c, uint32_t n) {
    return mem_r32(c, c->esp + 4u * n);
}
static inline void stdcall_ret(CPU *c, uint32_t nargs, uint32_t ret_val) {
    c->eax = ret_val;
    c->eip = mem_r32(c, c->esp);
    c->esp += 4u + 4u * nargs;
}

static uint32_t build_vtbl(CPU *c, const uint32_t *methods, size_t n) {
    uint32_t va = com_alloc_meta(c, (uint32_t)(n * 4u));
    for (size_t i = 0; i < n; i++) {
        mem_w32(c, va + (uint32_t)(i * 4u), COM_THUNK_BASE + methods[i] * 4u);
    }
    return va;
}

static uint32_t make_com_obj(CPU *c, uint32_t vtbl_va, uint32_t type_id, uint32_t obj_idx) {
    uint32_t va = com_alloc_meta(c, 16u);
    mem_w32(c, va + 0u, vtbl_va);
    mem_w32(c, va + 4u, type_id);
    mem_w32(c, va + 8u, obj_idx);
    mem_w32(c, va + 12u, 1u);
    return va;
}

void com_hle_shutdown(void) {
    for (uint32_t i = 0; i < MAX_DSB_OBJS; i++) {
        if (g_dsb_objs[i].used && g_dsb_objs[i].hal_handle >= 0) {
            ra2_audio_stop(g_dsb_objs[i].hal_handle);
            ra2_audio_destroy_buffer(g_dsb_objs[i].hal_handle);
            g_dsb_objs[i].hal_handle = -1;
        }
    }
    memset(g_bf_objs, 0, sizeof(g_bf_objs));
    memset(g_dds_objs, 0, sizeof(g_dds_objs));
    memset(g_dsb_objs, 0, sizeof(g_dsb_objs));
    g_bf_count = 0;
    g_vtbl_bf = g_vtbl_dd = g_vtbl_dds = g_vtbl_ddp = g_vtbl_ddc = g_vtbl_ds = g_vtbl_dsb = 0;
    g_com_mem_ptr = 0x7D020000u;
    dd_mode_w = 800; dd_mode_h = 600; dd_mode_bpp = 16;
}

void com_hle_init(CPU *c) {
    g_com_mem_ptr = 0x7D020000u;
    memset(g_bf_objs, 0, sizeof(g_bf_objs));
    memset(g_dds_objs, 0, sizeof(g_dds_objs));
    memset(g_dsb_objs, 0, sizeof(g_dsb_objs));
    g_bf_count = 0;
    g_bf_keys = g_bf_dec_blocks = g_bf_enc_blocks = 0;
    g_bf_log_next = 0;
    g_dd_calls = g_dds_locks = g_dds_presents = g_dds_dirty_marks = 0;
    g_primary_dirty = 0;
    g_primary_dirty_idx = 0;
    g_last_present_ms = 0;
    g_ds_calls = g_dsb_locks = 0;
    dd_mode_w = 800; dd_mode_h = 600; dd_mode_bpp = 16;

    static const uint32_t bf_m[] = {
        M_UNK_QI, M_UNK_ADDREF, M_UNK_RELEASE,
        M_BF_SUBMIT_KEY, M_BF_BLOCK_SIZE, M_BF_KEY_LENGTH, M_BF_ENCRYPT, M_BF_DECRYPT,
    };
    g_vtbl_bf = build_vtbl(c, bf_m, sizeof(bf_m) / sizeof(bf_m[0]));

    static const uint32_t dd_m[] = {
        M_UNK_QI, M_UNK_ADDREF, M_UNK_RELEASE,
        M_DD_COMPACT, M_DD_CREATE_CLIPPER, M_DD_CREATE_PALETTE, M_DD_CREATE_SURFACE,
        M_DD_DUPLICATE_SURFACE, M_DD_ENUM_DISPLAY_MODES, M_DD_ENUM_SURFACES, M_DD_FLIP_TO_GDI,
        M_DD_GET_CAPS, M_DD_GET_DISPLAY_MODE, M_DD_GET_FOURCC, M_DD_GET_GDI_SURFACE,
        M_DD_GET_MONITOR_FREQ, M_DD_GET_SCAN_LINE, M_DD_GET_VBLANK, M_DD_INITIALIZE,
        M_DD_RESTORE_DISPLAY_MODE, M_DD_SET_COOP_LEVEL, M_DD_SET_DISPLAY_MODE,
        M_DD_WAIT_VBLANK, M_DD_GET_AVAIL_VIDMEM,
    };
    g_vtbl_dd = build_vtbl(c, dd_m, sizeof(dd_m) / sizeof(dd_m[0]));

    static const uint32_t dds_m[] = {
        M_UNK_QI, M_UNK_ADDREF, M_UNK_RELEASE,
        M_DDS_ADD_ATTACHED, M_DDS_ADD_OVERLAY_DIRTY, M_DDS_BLT, M_DDS_BLT_BATCH,
        M_DDS_BLT_FAST, M_DDS_DEL_ATTACHED, M_DDS_ENUM_ATTACHED, M_DDS_ENUM_OVERLAY,
        M_DDS_FLIP, M_DDS_GET_ATTACHED, M_DDS_GET_BLT_STATUS, M_DDS_GET_CAPS,
        M_DDS_GET_CLIPPER, M_DDS_GET_COLORKEY, M_DDS_GET_DC, M_DDS_GET_FLIP_STATUS,
        M_DDS_GET_OVERLAY_POS, M_DDS_GET_PALETTE, M_DDS_GET_PIXEL_FORMAT, M_DDS_GET_SURFACE_DESC,
        M_DDS_INITIALIZE, M_DDS_IS_LOST, M_DDS_LOCK, M_DDS_RELEASE_DC, M_DDS_RESTORE,
        M_DDS_SET_CLIPPER, M_DDS_SET_COLORKEY, M_DDS_SET_OVERLAY_POS, M_DDS_SET_PALETTE,
        M_DDS_UNLOCK, M_DDS_UPDATE_OVERLAY, M_DDS_UPDATE_OVERLAY_DISP, M_DDS_UPDATE_OVERLAY_Z,
    };
    g_vtbl_dds = build_vtbl(c, dds_m, sizeof(dds_m) / sizeof(dds_m[0]));

    static const uint32_t ddp_m[] = {
        M_UNK_QI, M_UNK_ADDREF, M_UNK_RELEASE,
        M_DDP_GET_CAPS, M_DDP_GET_ENTRIES, M_DDP_INITIALIZE, M_DDP_SET_ENTRIES,
    };
    g_vtbl_ddp = build_vtbl(c, ddp_m, sizeof(ddp_m) / sizeof(ddp_m[0]));

    static const uint32_t ddc_m[] = {
        M_UNK_QI, M_UNK_ADDREF, M_UNK_RELEASE,
        M_DDC_GET_CLIP_LIST, M_DDC_GET_HWND, M_DDC_INITIALIZE, M_DDC_IS_CHANGED,
        M_DDC_SET_CLIP_LIST, M_DDC_SET_HWND,
    };
    g_vtbl_ddc = build_vtbl(c, ddc_m, sizeof(ddc_m) / sizeof(ddc_m[0]));

    static const uint32_t ds_m[] = {
        M_UNK_QI, M_UNK_ADDREF, M_UNK_RELEASE,
        M_DS_CREATE_BUF, M_DS_GET_CAPS, M_DS_DUPLICATE_BUF, M_DS_SET_COOP_LEVEL,
        M_DS_COMPACT, M_DS_GET_SPEAKER, M_DS_SET_SPEAKER, M_DS_INITIALIZE,
    };
    g_vtbl_ds = build_vtbl(c, ds_m, sizeof(ds_m) / sizeof(ds_m[0]));

    static const uint32_t dsb_m[] = {
        M_UNK_QI, M_UNK_ADDREF, M_UNK_RELEASE,
        M_DSB_GET_CAPS, M_DSB_GET_CUR_POS, M_DSB_GET_FORMAT, M_DSB_GET_VOLUME,
        M_DSB_GET_PAN, M_DSB_GET_FREQ, M_DSB_GET_STATUS, M_DSB_INITIALIZE,
        M_DSB_LOCK, M_DSB_PLAY, M_DSB_SET_CUR_POS, M_DSB_SET_FORMAT,
        M_DSB_SET_VOLUME, M_DSB_SET_PAN, M_DSB_SET_FREQ, M_DSB_STOP,
        M_DSB_UNLOCK, M_DSB_RESTORE,
    };
    g_vtbl_dsb = build_vtbl(c, dsb_m, sizeof(dsb_m) / sizeof(dsb_m[0]));
}

uint32_t com_create_blowfish(CPU *c) {
    uint32_t idx = g_bf_count % MAX_BF_OBJS;
    g_bf_count++;
    ra2_bf_init(&g_bf_objs[idx]);
    return make_com_obj(c, g_vtbl_bf, COM_TYPE_BLOWFISH, idx);
}

uint32_t com_create_directdraw(CPU *c) {
    g_dd_calls++;
    return make_com_obj(c, g_vtbl_dd, COM_TYPE_DDRAW, 0);
}

uint32_t com_create_directsound(CPU *c) {
    g_ds_calls++;
    return make_com_obj(c, g_vtbl_ds, COM_TYPE_DSOUND, 0);
}

static void write_dd_pixfmt(CPU *c, uint32_t pf_va, uint32_t bpp) {
    memset(c->mem + pf_va, 0, 32);
    mem_w32(c, pf_va + 0u, 32u); /* dwSize */
    if (bpp == 8) {
        mem_w32(c, pf_va + 4u, 0x00000060u); /* DDPF_RGB | DDPF_PALETTEINDEXED8 */
        mem_w32(c, pf_va + 12u, 8u);
    } else if (bpp == 32) {
        mem_w32(c, pf_va + 4u, 0x00000040u); /* DDPF_RGB */
        mem_w32(c, pf_va + 12u, 32u);
        mem_w32(c, pf_va + 16u, 0x00FF0000u);
        mem_w32(c, pf_va + 20u, 0x0000FF00u);
        mem_w32(c, pf_va + 24u, 0x000000FFu);
    } else {
        mem_w32(c, pf_va + 4u, 0x00000040u); /* DDPF_RGB (RGB565) */
        mem_w32(c, pf_va + 12u, 16u);
        mem_w32(c, pf_va + 16u, 0x0000F800u);
        mem_w32(c, pf_va + 20u, 0x000007E0u);
        mem_w32(c, pf_va + 24u, 0x0000001Fu);
    }
}

static void present_dds_to_hal(CPU *c, const dds_obj_t *s, int allow_yield) {
    ra2_surface_lock_t lk;
    if (ra2_video_lock(&lk) == 0 && lk.pixels) {
        uint32_t rows = (s->height < lk.height) ? s->height : lk.height;
        uint32_t row_bytes = (s->pitch < lk.pitch) ? s->pitch : lk.pitch;
        for (uint32_t y = 0; y < rows; y++) {
            memcpy((uint8_t *)lk.pixels + y * lk.pitch,
                   c->mem + s->shadow_va + y * s->pitch, row_bytes);
        }
        ra2_video_unlock(NULL);
        int present_rc = ra2_video_present();
        g_dds_presents++;
        g_last_present_ms = ra2_hal_time_ms();
        /* HAL has released callback_held, so the guest may now yield or halt. */
        if (allow_yield && present_rc == 0) {
            ra2_thread_yield();
            ra2_aot_check_stop();
        }
    }
}

static void flush_primary_present(CPU *c, int allow_yield) {
    if (!g_primary_dirty) return;
    g_primary_dirty = 0;
    if (g_primary_dirty_idx < MAX_DDS_OBJS && g_dds_objs[g_primary_dirty_idx].used) {
        present_dds_to_hal(c, &g_dds_objs[g_primary_dirty_idx], allow_yield);
    }
}

void com_hle_flush_present(CPU *c) {
    flush_primary_present(c, 1);
}

void com_hle_flush_present_noyield(CPU *c) {
    flush_primary_present(c, 0);
}

static void mark_primary_dirty(CPU *c, uint32_t idx) {
    g_primary_dirty = 1;
    g_primary_dirty_idx = idx;
    g_dds_dirty_marks++;
    /* Fallback for tight render/loading loops that do not pump messages or sleep. */
    uint64_t now_ms = ra2_hal_time_ms();
    if (g_last_present_ms != 0 && now_ms >= g_last_present_ms + 33u) {
        flush_primary_present(c, 1);
    }
}

static uint32_t create_dds_obj(CPU *c, uint32_t w, uint32_t h, uint32_t bpp, int is_primary) {
    for (uint32_t i = 0; i < MAX_DDS_OBJS; i++) {
        if (!g_dds_objs[i].used) {
            dds_obj_t *s = &g_dds_objs[i];
            s->used = 1;
            s->is_primary = is_primary;
            s->width = w ? w : dd_mode_w;
            s->height = h ? h : dd_mode_h;
            s->bpp = bpp ? bpp : dd_mode_bpp;
            s->pitch = s->width * (s->bpp / 8u);
            s->shadow_va = win32_guest_alloc(c, s->pitch * s->height, 1);
            s->attached_va = 0;
            return make_com_obj(c, g_vtbl_dds, COM_TYPE_DDSURF, i);
        }
    }
    return 0;
}

static void diag_dsb(CPU *c, const char *ev, uint32_t idx, uint32_t val) {
    if (!(ra2_log_mask & RA2_LOG_DIAG) || idx >= MAX_DSB_OBJS) return;
    dsb_obj_t *b = &g_dsb_objs[idx];
    uint32_t pc = 0, wc = 0, st = 0;
    if (b->used && b->hal_handle >= 0) {
        ra2_audio_get_position(b->hal_handle, &pc, &wc);
        st = ra2_audio_get_status(b->hal_handle);
    }
    fprintf(stderr, "[diag] t=%u frame=%u tid=0x%x DS %s buf=%u val=0x%x bytes=%u pos=%u status=0x%x ret=0x%08x\n",
            (unsigned)ra2_hal_time_ms(), (unsigned)mem_r32(c, 0x00A8ED84u), (unsigned)ra2_thread_current_tid(),
            ev, (unsigned)idx, (unsigned)val, (unsigned)b->buffer_bytes, (unsigned)pc, (unsigned)st, (unsigned)arg(c, 0));
}

void com_hle_call(CPU *c, uint32_t thunk_va) {
    uint32_t mid = (thunk_va - COM_THUNK_BASE) >> 2;
    uint32_t self = arg(c, 1);
    uint32_t obj_idx = self ? mem_r32(c, self + 8u) : 0u;

    /* Shared IUnknown */
    if (mid == M_UNK_QI) {
        uint32_t ppv = arg(c, 3);
        if (ppv) mem_w32(c, ppv, self);
        if (self) mem_w32(c, self + 12u, mem_r32(c, self + 12u) + 1u);
        stdcall_ret(c, 3, 0u); /* S_OK */
        return;
    }
    if (mid == M_UNK_ADDREF) {
        uint32_t rc = self ? mem_r32(c, self + 12u) + 1u : 1u;
        if (self) mem_w32(c, self + 12u, rc);
        stdcall_ret(c, 1, rc);
        return;
    }
    if (mid == M_UNK_RELEASE) {
        uint32_t rc = (self && mem_r32(c, self + 12u) > 0) ? mem_r32(c, self + 12u) - 1u : 0u;
        if (self) mem_w32(c, self + 12u, rc);
        if (self && mem_r32(c, self + 4u) == COM_TYPE_DSBUF) {
            diag_dsb(c, "Release", obj_idx, rc);
            /* The game recreates a channel's buffer whenever the format changes.
             * Give the slot back, or the HAL pool (32 buffers) runs dry. */
            if (rc == 0u && obj_idx < MAX_DSB_OBJS && g_dsb_objs[obj_idx].used) {
                dsb_obj_t *b = &g_dsb_objs[obj_idx];
                if (b->hal_handle >= 0) {
                    ra2_audio_stop(b->hal_handle);
                    ra2_audio_destroy_buffer(b->hal_handle);
                }
                b->hal_handle = -1;
                b->used = 0;
                mem_w32(c, self + 8u, MAX_DSB_OBJS); /* detach the dead object from the slot */
            }
        }
        stdcall_ret(c, 1, rc);
        return;
    }

    /* ==================== IBlowfish ==================== */
    if (mid == M_BF_SUBMIT_KEY) {
        /* (this, int length, const void *key) */
        int len = (int)arg(c, 2);
        uint32_t key_va = arg(c, 3);
        if (obj_idx < MAX_BF_OBJS) {
            ra2_bf_submit_key(&g_bf_objs[obj_idx], key_va ? (c->mem + key_va) : NULL, len);
            g_bf_keys++;
            g_bf_log_next = 1;
        }
        stdcall_ret(c, 3, 0u);
        return;
    }
    if (mid == M_BF_BLOCK_SIZE) { stdcall_ret(c, 1, 8u); return; }
    if (mid == M_BF_KEY_LENGTH) { stdcall_ret(c, 1, 56u); return; }
    if (mid == M_BF_ENCRYPT) {
        int len = (int)arg(c, 2);
        uint32_t src_va = arg(c, 3), dst_va = arg(c, 4);
        int out = len;
        if (obj_idx < MAX_BF_OBJS && src_va && dst_va) {
            out = ra2_bf_encrypt(&g_bf_objs[obj_idx], c->mem + src_va, len, c->mem + dst_va);
            g_bf_enc_blocks += (uint64_t)(len / 8);
        }
        stdcall_ret(c, 4, (uint32_t)out);
        return;
    }
    if (mid == M_BF_DECRYPT) {
        int len = (int)arg(c, 2);
        uint32_t src_va = arg(c, 3), dst_va = arg(c, 4);
        int out = len;
        if (obj_idx < MAX_BF_OBJS && src_va && dst_va) {
            out = ra2_bf_decrypt(&g_bf_objs[obj_idx], c->mem + src_va, len, c->mem + dst_va);
            g_bf_dec_blocks += (uint64_t)(len / 8);
            if (g_bf_log_next && len >= 8) {
                g_bf_log_next = 0;
                uint16_t fcnt = mem_r16(c, dst_va);
                uint32_t dsz  = mem_r32(c, dst_va + 2u);
                RA2_LOG(RA2_LOG_FILE, "    [IBlowfish] First decrypted header: count=%u data_size=%u (0x%08x)\n", fcnt, dsz, dsz);
            }
        }
        stdcall_ret(c, 4, (uint32_t)out);
        return;
    }

    /* ==================== IDirectDraw ==================== */
    if (mid >= 20 && mid < 50) {
        g_dd_calls++;
        switch (mid) {
        case M_DD_COMPACT:
        case M_DD_FLIP_TO_GDI:
        case M_DD_RESTORE_DISPLAY_MODE:
            stdcall_ret(c, 1, 0u); return;
        case M_DD_INITIALIZE:
            stdcall_ret(c, 2, 0u); return;
        case M_DD_SET_COOP_LEVEL:
            stdcall_ret(c, 3, 0u); return;
        case M_DD_SET_DISPLAY_MODE: {
            g_primary_dirty = 0;
            uint32_t w = arg(c, 2), h = arg(c, 3), bpp = arg(c, 4);
            if (w && h) { dd_mode_w = w; dd_mode_h = h; }
            if (bpp) dd_mode_bpp = bpp;
            ra2_pixel_format_t fmt = (dd_mode_bpp == 8) ? RA2_PIXFMT_INDEX8 :
                                     (dd_mode_bpp == 32 ? RA2_PIXFMT_BGRA8888 : RA2_PIXFMT_RGB565);
            ra2_video_set_mode(dd_mode_w, dd_mode_h, fmt);
            RA2_LOG(RA2_LOG_VIDEO, "[DDraw] SetDisplayMode(%ux%ux%u)\n", dd_mode_w, dd_mode_h, dd_mode_bpp);
            stdcall_ret(c, 4, 0u);
            return;
        }
        case M_DD_GET_DISPLAY_MODE: {
            uint32_t ddsd = arg(c, 2);
            if (ddsd) {
                uint32_t sz = mem_r32(c, ddsd);
                if (sz < 108) sz = 108;
                memset(c->mem + ddsd + 4u, 0, sz - 4u);
                mem_w32(c, ddsd + 4u, 0x0000100Eu); /* HEIGHT|WIDTH|PITCH|PIXELFORMAT */
                mem_w32(c, ddsd + 8u, dd_mode_h);
                mem_w32(c, ddsd + 12u, dd_mode_w);
                mem_w32(c, ddsd + 16u, dd_mode_w * (dd_mode_bpp / 8u));
                write_dd_pixfmt(c, ddsd + 72u, dd_mode_bpp);
            }
            stdcall_ret(c, 2, 0u);
            return;
        }
        case M_DD_GET_CAPS: {
            uint32_t c1 = arg(c, 2), c2 = arg(c, 3);
            if (c1) {
                uint32_t sz = mem_r32(c, c1);
                if (sz >= 64) {
                    mem_w32(c, c1 + 4u, 0x00000040u); /* DDCAPS_BLT */
                    mem_w32(c, c1 + 44u, 16u << 20);  /* dwVidMemTotal */
                    mem_w32(c, c1 + 48u, 16u << 20);  /* dwVidMemFree */
                }
            }
            if (c2) {
                uint32_t sz = mem_r32(c, c2);
                if (sz >= 64) {
                    mem_w32(c, c2 + 4u, 0x00000040u);
                    mem_w32(c, c2 + 44u, 16u << 20);
                    mem_w32(c, c2 + 48u, 16u << 20);
                }
            }
            stdcall_ret(c, 3, 0u);
            return;
        }
        case M_DD_CREATE_SURFACE: {
            uint32_t ddsd = arg(c, 2), out_pp = arg(c, 3);
            uint32_t flags = ddsd ? mem_r32(c, ddsd + 4u) : 0u;
            uint32_t h = (flags & 2u) ? mem_r32(c, ddsd + 8u) : dd_mode_h;
            uint32_t w = (flags & 4u) ? mem_r32(c, ddsd + 12u) : dd_mode_w;
            uint32_t caps = (flags & 1u) ? mem_r32(c, ddsd + 104u) : 0u;
            int is_prim = (caps & 0x00000200u) != 0; /* DDSCAPS_PRIMARYSURFACE */
            uint32_t surf_va = create_dds_obj(c, w, h, dd_mode_bpp, is_prim);
            if (is_prim && (caps & 0x00000010u)) { /* DDSCAPS_FLIP -> attach backbuffer */
                uint32_t sidx = mem_r32(c, surf_va + 8u);
                g_dds_objs[sidx].attached_va = create_dds_obj(c, w, h, dd_mode_bpp, 0);
            }
            if (out_pp) mem_w32(c, out_pp, surf_va);
            RA2_LOG(RA2_LOG_VIDEO, "[DDraw] CreateSurface(%ux%u primary=%d) = 0x%08x\n", w, h, is_prim, surf_va);
            stdcall_ret(c, 4, surf_va ? 0u : 0x8007000Eu);
            return;
        }
        case M_DD_CREATE_PALETTE: {
            uint32_t entries_va = arg(c, 3), out_pp = arg(c, 4);
            if (entries_va) ra2_video_set_palette_rgb(0, 256, c->mem + entries_va);
            uint32_t pal_va = make_com_obj(c, g_vtbl_ddp, COM_TYPE_DDPAL, 0);
            if (out_pp) mem_w32(c, out_pp, pal_va);
            stdcall_ret(c, 5, 0u);
            return;
        }
        case M_DD_CREATE_CLIPPER: {
            uint32_t out_pp = arg(c, 3);
            uint32_t cl_va = make_com_obj(c, g_vtbl_ddc, COM_TYPE_DDCLIP, 0);
            if (out_pp) mem_w32(c, out_pp, cl_va);
            stdcall_ret(c, 4, 0u);
            return;
        }
        case M_DD_WAIT_VBLANK: stdcall_ret(c, 3, 0u); return;
        case M_DD_GET_VBLANK: {
            uint32_t p = arg(c, 2);
            if (p) mem_w32(c, p, 1u);
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DD_GET_MONITOR_FREQ: {
            uint32_t p = arg(c, 2);
            if (p) mem_w32(c, p, 60u);
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DD_GET_SCAN_LINE: {
            uint32_t p = arg(c, 2);
            if (p) mem_w32(c, p, 0u);
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DD_GET_AVAIL_VIDMEM: {
            uint32_t tot = arg(c, 3), fr = arg(c, 4);
            if (tot) mem_w32(c, tot, 16u << 20);
            if (fr) mem_w32(c, fr, 16u << 20);
            stdcall_ret(c, 4, 0u); return;
        }
        case M_DD_ENUM_DISPLAY_MODES:
        case M_DD_ENUM_SURFACES:
            stdcall_ret(c, 5, 0u); return;
        default:
            stdcall_ret(c, 3, 0u); return;
        }
    }

    /* ==================== IDirectDrawSurface ==================== */
    if (mid >= 50 && mid < 90) {
        dds_obj_t *s = (obj_idx < MAX_DDS_OBJS && g_dds_objs[obj_idx].used) ? &g_dds_objs[obj_idx] : NULL;
        switch (mid) {
        case M_DDS_IS_LOST:
        case M_DDS_RESTORE:
            stdcall_ret(c, 1, 0u); return;
        case M_DDS_LOCK: {
            uint32_t ddsd = arg(c, 3);
            g_dds_locks++;
            if (s && ddsd) {
                mem_w32(c, ddsd + 4u, mem_r32(c, ddsd + 4u) | 0x0000180Eu);
                mem_w32(c, ddsd + 8u, s->height);
                mem_w32(c, ddsd + 12u, s->width);
                mem_w32(c, ddsd + 16u, s->pitch);
                mem_w32(c, ddsd + 36u, s->shadow_va); /* 32-bit guest VA! */
                write_dd_pixfmt(c, ddsd + 72u, s->bpp);
            }
            stdcall_ret(c, 5, 0u); return;
        }
        case M_DDS_UNLOCK: {
            if (s && s->is_primary) mark_primary_dirty(c, (uint32_t)(s - g_dds_objs));
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DDS_FLIP: {
            g_primary_dirty = 0;
            if (s && s->attached_va) {
                uint32_t bidx = mem_r32(c, s->attached_va + 8u);
                if (bidx < MAX_DDS_OBJS && g_dds_objs[bidx].used) {
                    present_dds_to_hal(c, &g_dds_objs[bidx], 1);
                }
            } else if (s) {
                present_dds_to_hal(c, s, 1);
            }
            stdcall_ret(c, 3, 0u); return;
        }
        case M_DDS_BLT: {
            uint32_t drect = arg(c, 2), src_va = arg(c, 3), srect = arg(c, 4), flags = arg(c, 5), fx = arg(c, 6);
            if (s && (flags & 0x00000400u) && fx) { /* DDBLT_COLORFILL */
                uint32_t col = mem_r32(c, fx + 80u);
                int32_t x0 = drect ? (int32_t)mem_r32(c, drect) : 0;
                int32_t y0 = drect ? (int32_t)mem_r32(c, drect + 4u) : 0;
                int32_t x1 = drect ? (int32_t)mem_r32(c, drect + 8u) : (int32_t)s->width;
                int32_t y1 = drect ? (int32_t)mem_r32(c, drect + 12u) : (int32_t)s->height;
                if (x0 < 0) x0 = 0;
                if (y0 < 0) y0 = 0;
                if (x1 > (int32_t)s->width) x1 = (int32_t)s->width;
                if (y1 > (int32_t)s->height) y1 = (int32_t)s->height;
                uint32_t bpp_bytes = s->bpp / 8u;
                for (int32_t y = y0; y < y1; y++) {
                    for (int32_t x = x0; x < x1; x++) {
                        uint32_t off = s->shadow_va + (uint32_t)y * s->pitch + (uint32_t)x * bpp_bytes;
                        if (bpp_bytes == 2) mem_w16(c, off, (uint16_t)col);
                        else if (bpp_bytes == 4) mem_w32(c, off, col);
                        else mem_w8(c, off, (uint8_t)col);
                    }
                }
            } else if (s && src_va) {
                uint32_t sidx = mem_r32(c, src_va + 8u);
                if (sidx < MAX_DDS_OBJS && g_dds_objs[sidx].used) {
                    dds_obj_t *src = &g_dds_objs[sidx];
                    int32_t dx0 = drect ? (int32_t)mem_r32(c, drect) : 0;
                    int32_t dy0 = drect ? (int32_t)mem_r32(c, drect + 4u) : 0;
                    int32_t sx0 = srect ? (int32_t)mem_r32(c, srect) : 0;
                    int32_t sy0 = srect ? (int32_t)mem_r32(c, srect + 4u) : 0;
                    int32_t cw = srect ? ((int32_t)mem_r32(c, srect + 8u) - sx0) : (int32_t)src->width;
                    int32_t ch = srect ? ((int32_t)mem_r32(c, srect + 12u) - sy0) : (int32_t)src->height;
                    if (dx0 + cw > (int32_t)s->width) cw = (int32_t)s->width - dx0;
                    if (dy0 + ch > (int32_t)s->height) ch = (int32_t)s->height - dy0;
                    uint32_t bpp_bytes = s->bpp / 8u;
                    if (cw > 0 && ch > 0) {
                        for (int32_t y = 0; y < ch; y++) {
                            memcpy(c->mem + s->shadow_va + (uint32_t)(dy0 + y) * s->pitch + (uint32_t)dx0 * bpp_bytes,
                                   c->mem + src->shadow_va + (uint32_t)(sy0 + y) * src->pitch + (uint32_t)sx0 * bpp_bytes,
                                   (uint32_t)cw * bpp_bytes);
                        }
                    }
                }
            }
            if (s && s->is_primary) mark_primary_dirty(c, (uint32_t)(s - g_dds_objs));
            stdcall_ret(c, 6, 0u); return;
        }
        case M_DDS_BLT_FAST: {
            uint32_t dx = arg(c, 2), dy = arg(c, 3), src_va = arg(c, 4), srect = arg(c, 5);
            if (s && src_va) {
                uint32_t sidx = mem_r32(c, src_va + 8u);
                if (sidx < MAX_DDS_OBJS && g_dds_objs[sidx].used) {
                    dds_obj_t *src = &g_dds_objs[sidx];
                    uint32_t sx0 = srect ? mem_r32(c, srect) : 0;
                    uint32_t sy0 = srect ? mem_r32(c, srect + 4u) : 0;
                    uint32_t cw = srect ? (mem_r32(c, srect + 8u) - sx0) : src->width;
                    uint32_t ch = srect ? (mem_r32(c, srect + 12u) - sy0) : src->height;
                    uint32_t bpp_bytes = s->bpp / 8u;
                    for (uint32_t y = 0; y < ch && dy + y < s->height; y++) {
                        memcpy(c->mem + s->shadow_va + (dy + y) * s->pitch + dx * bpp_bytes,
                               c->mem + src->shadow_va + (sy0 + y) * src->pitch + sx0 * bpp_bytes,
                               cw * bpp_bytes);
                    }
                }
            }
            if (s && s->is_primary) mark_primary_dirty(c, (uint32_t)(s - g_dds_objs));
            stdcall_ret(c, 6, 0u); return;
        }
        case M_DDS_GET_ATTACHED: {
            uint32_t out_pp = arg(c, 3);
            if (out_pp) mem_w32(c, out_pp, (s && s->attached_va) ? s->attached_va : self);
            stdcall_ret(c, 3, 0u); return;
        }
        case M_DDS_GET_PIXEL_FORMAT: {
            uint32_t pf = arg(c, 2);
            if (pf) write_dd_pixfmt(c, pf, s ? s->bpp : dd_mode_bpp);
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DDS_GET_SURFACE_DESC: {
            uint32_t ddsd = arg(c, 2);
            if (s && ddsd) {
                mem_w32(c, ddsd + 4u, 0x0000100Eu);
                mem_w32(c, ddsd + 8u, s->height);
                mem_w32(c, ddsd + 12u, s->width);
                mem_w32(c, ddsd + 16u, s->pitch);
                write_dd_pixfmt(c, ddsd + 72u, s->bpp);
            }
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DDS_GET_CAPS: {
            uint32_t p = arg(c, 2);
            if (p) mem_w32(c, p, (s && s->is_primary) ? 0x00000200u : 0x00000040u);
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DDS_GET_DC: {
            uint32_t p = arg(c, 2);
            if (p) mem_w32(c, p, 0x00090001u);
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DDS_RELEASE_DC:
        case M_DDS_SET_CLIPPER:
        case M_DDS_SET_PALETTE:
        case M_DDS_GET_BLT_STATUS:
        case M_DDS_GET_FLIP_STATUS:
            stdcall_ret(c, 2, 0u); return;
        case M_DDS_SET_COLORKEY:
        case M_DDS_GET_COLORKEY:
            stdcall_ret(c, 3, 0u); return;
        default:
            stdcall_ret(c, 2, 0u); return;
        }
    }

    /* ==================== IDirectDrawPalette / Clipper ==================== */
    if (mid == M_DDP_SET_ENTRIES) {
        uint32_t start = arg(c, 3), count = arg(c, 4), entries_va = arg(c, 5);
        if (entries_va) ra2_video_set_palette_rgb(start, count, c->mem + entries_va);
        stdcall_ret(c, 5, 0u); return;
    }
    if (mid == M_DDP_GET_ENTRIES) { stdcall_ret(c, 5, 0u); return; }
    if (mid == M_DDP_GET_CAPS) { stdcall_ret(c, 2, 0u); return; }
    if (mid == M_DDP_INITIALIZE) { stdcall_ret(c, 4, 0u); return; }
    if (mid == M_DDC_SET_HWND) { stdcall_ret(c, 3, 0u); return; }
    if (mid >= 100 && mid < 110) { stdcall_ret(c, 2, 0u); return; }

    /* ==================== IDirectSound ==================== */
    if (mid >= 110 && mid < 120) {
        g_ds_calls++;
        switch (mid) {
        case M_DS_CREATE_BUF: {
            uint32_t desc_va = arg(c, 2), out_pp = arg(c, 3);
            uint32_t flags = desc_va ? mem_r32(c, desc_va + 4u) : 0u;
            uint32_t bbytes = desc_va ? mem_r32(c, desc_va + 8u) : 0u;
            uint32_t wfx_va = desc_va ? mem_r32(c, desc_va + 16u) : 0u;
            int is_prim = (flags & 1u) != 0;
            ra2_audio_desc_t ad = { 22050, 2, 16, bbytes ? bbytes : 65536u };
            if (wfx_va) {
                ad.channels = mem_r16(c, wfx_va + 2u);
                ad.sample_rate = mem_r32(c, wfx_va + 4u);
                ad.bits_per_sample = mem_r16(c, wfx_va + 14u);
            }
            for (uint32_t i = 0; i < MAX_DSB_OBJS; i++) {
                if (!g_dsb_objs[i].used) {
                    dsb_obj_t *b = &g_dsb_objs[i];
                    b->used = 1;
                    b->is_primary = is_prim;
                    b->buffer_bytes = ad.buffer_bytes;
                    b->sample_rate = ad.sample_rate;
                    b->channels = ad.channels;
                    b->bits = ad.bits_per_sample;
                    b->volume = 0;
                    b->pan = 0;
                    b->hal_handle = is_prim ? -1 : ra2_audio_create_buffer(&ad);
                    b->lock_offset = b->lock_bytes1 = b->lock_bytes2 = 0;
                    if (b->shadow_va && b->shadow_cap >= ad.buffer_bytes) {
                        memset(c->mem + b->shadow_va, 0, ad.buffer_bytes);
                    } else {
                        b->shadow_va = win32_guest_alloc(c, ad.buffer_bytes, 1);
                        b->shadow_cap = b->shadow_va ? ad.buffer_bytes : 0u;
                    }
                    uint32_t obj_va = make_com_obj(c, g_vtbl_dsb, COM_TYPE_DSBUF, i);
                    diag_dsb(c, "Create", i, flags);
                    if (out_pp) mem_w32(c, out_pp, obj_va);
                    stdcall_ret(c, 4, 0u);
                    return;
                }
            }
            stdcall_ret(c, 4, 0x8007000Eu); return;
        }
        case M_DS_SET_COOP_LEVEL: stdcall_ret(c, 3, 0u); return;
        case M_DS_GET_CAPS: {
            uint32_t p = arg(c, 2);
            if (p) {
                uint32_t sz = mem_r32(c, p);
                if (sz >= 20) {
                    mem_w32(c, p + 4u, 0x00000FFFu);
                    mem_w32(c, p + 8u, 100u);
                    mem_w32(c, p + 12u, 100000u);
                }
            }
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DS_COMPACT: stdcall_ret(c, 1, 0u); return;
        default:
            RA2_LOG(RA2_LOG_DIAG, "[diag] t=%u DS stub method mid=%u ret=0x%08x\n", (unsigned)ra2_hal_time_ms(), (unsigned)mid, (unsigned)arg(c, 0));
            stdcall_ret(c, 2, 0u); return;
        }
    }

    /* ==================== IDirectSoundBuffer ==================== */
    if (mid >= 120 && mid < 145) {
        dsb_obj_t *b = (obj_idx < MAX_DSB_OBJS && g_dsb_objs[obj_idx].used) ? &g_dsb_objs[obj_idx] : NULL;
        switch (mid) {
        case M_DSB_LOCK: {
            uint32_t off = arg(c, 2), bytes = arg(c, 3);
            uint32_t pp1 = arg(c, 4), pb1 = arg(c, 5), pp2 = arg(c, 6), pb2 = arg(c, 7), flags = arg(c, 8);
            g_dsb_locks++;
            RA2_LOG(RA2_LOG_COM, "[DS] Lock buf=%u off=%u bytes=%u flags=0x%x\n", obj_idx, off, bytes, flags);
            if (b && b->buffer_bytes > 0) {
                if (flags & 2u) bytes = b->buffer_bytes; /* DSBLOCK_ENTIREBUFFER */
                off %= b->buffer_bytes;
                if (bytes > b->buffer_bytes) bytes = b->buffer_bytes;
                uint32_t b1 = (off + bytes <= b->buffer_bytes) ? bytes : (b->buffer_bytes - off);
                uint32_t b2 = bytes - b1;
                b->lock_offset = off;
                b->lock_bytes1 = b1;
                b->lock_bytes2 = b2;
                if (pp1) mem_w32(c, pp1, b->shadow_va + off);
                if (pb1) mem_w32(c, pb1, b1);
                if (pp2) mem_w32(c, pp2, b2 ? b->shadow_va : 0u);
                if (pb2) mem_w32(c, pb2, b2);
            }
            stdcall_ret(c, 8, 0u); return;
        }
        case M_DSB_UNLOCK: {
            uint32_t p1 = arg(c, 2), b1 = arg(c, 3), p2 = arg(c, 4), b2 = arg(c, 5);
            if (b && b->hal_handle >= 0) {
                if (p1 && b1) ra2_audio_write(b->hal_handle, p1 - b->shadow_va, c->mem + p1, b1);
                if (p2 && b2) ra2_audio_write(b->hal_handle, p2 - b->shadow_va, c->mem + p2, b2);
            }
            stdcall_ret(c, 5, 0u); return;
        }
        case M_DSB_PLAY: {
            uint32_t flags = arg(c, 4);
            RA2_LOG(RA2_LOG_COM, "[DS] Play buf=%u hal=%d flags=0x%x bytes=%u status=0x%x\n", obj_idx, b ? b->hal_handle : -1, flags, b ? b->buffer_bytes : 0u, (b && b->hal_handle >= 0) ? ra2_audio_get_status(b->hal_handle) : 0u);
            diag_dsb(c, "Play", obj_idx, flags);
            if (b && b->hal_handle >= 0) ra2_audio_play(b->hal_handle, flags);
            stdcall_ret(c, 4, 0u); return;
        }
        case M_DSB_STOP:
            RA2_LOG(RA2_LOG_COM, "[DS] Stop buf=%u hal=%d status=0x%x\n", obj_idx, b ? b->hal_handle : -1, (b && b->hal_handle >= 0) ? ra2_audio_get_status(b->hal_handle) : 0u);
            diag_dsb(c, "Stop", obj_idx, 0u);
            if (b && b->hal_handle >= 0) ra2_audio_stop(b->hal_handle);
            stdcall_ret(c, 1, 0u); return;
        case M_DSB_RESTORE:
            stdcall_ret(c, 1, 0u); return;
        case M_DSB_SET_CUR_POS:
            diag_dsb(c, "SetPos", obj_idx, arg(c, 2));
            if (b && b->hal_handle >= 0) ra2_audio_set_position(b->hal_handle, arg(c, 2));
            stdcall_ret(c, 2, 0u); return;
        case M_DSB_GET_CUR_POS: {
            uint32_t pp = arg(c, 2), pw = arg(c, 3);
            uint32_t pc = 0, wc = 0;
            if (b && b->hal_handle >= 0) ra2_audio_get_position(b->hal_handle, &pc, &wc);
            if (pp) mem_w32(c, pp, pc);
            if (pw) mem_w32(c, pw, wc);
            stdcall_ret(c, 3, 0u); return;
        }
        case M_DSB_GET_STATUS: {
            uint32_t ps = arg(c, 2);
            uint32_t st = (b && b->hal_handle >= 0) ? ra2_audio_get_status(b->hal_handle) : 0u;
            if (ps) mem_w32(c, ps, st);
            stdcall_ret(c, 2, 0u); return;
        }
        case M_DSB_SET_VOLUME:
            if (b) { b->volume = (int32_t)arg(c, 2); if (b->hal_handle >= 0) ra2_audio_set_volume(b->hal_handle, b->volume); }
            stdcall_ret(c, 2, 0u); return;
        case M_DSB_GET_VOLUME:
            if (arg(c, 2)) mem_w32(c, arg(c, 2), b ? (uint32_t)b->volume : 0u);
            stdcall_ret(c, 2, 0u); return;
        case M_DSB_SET_PAN:
            if (b) { b->pan = (int32_t)arg(c, 2); if (b->hal_handle >= 0) ra2_audio_set_pan(b->hal_handle, b->pan); }
            stdcall_ret(c, 2, 0u); return;
        case M_DSB_GET_PAN:
            if (arg(c, 2)) mem_w32(c, arg(c, 2), b ? (uint32_t)b->pan : 0u);
            stdcall_ret(c, 2, 0u); return;
        case M_DSB_SET_FREQ:
            if (b) { b->sample_rate = arg(c, 2); if (b->hal_handle >= 0) ra2_audio_set_frequency(b->hal_handle, b->sample_rate); }
            stdcall_ret(c, 2, 0u); return;
        case M_DSB_GET_FREQ:
            if (arg(c, 2)) mem_w32(c, arg(c, 2), b ? b->sample_rate : 22050u);
            stdcall_ret(c, 2, 0u); return;
        case M_DSB_SET_FORMAT:
            stdcall_ret(c, 2, 0u); return;
        case M_DSB_GET_FORMAT:
            diag_dsb(c, "GetFormatStub", obj_idx, 0u);
            stdcall_ret(c, 4, 0u); return;
        default:
            diag_dsb(c, "StubMethod", obj_idx, mid);
            stdcall_ret(c, 2, 0u); return;
        }
    }

    fprintf(stderr, "[UNHANDLED COM] thunk=0x%08x mid=%u self=0x%08x\n", thunk_va, mid, self);
    ra2_halt_fatal_error(c, 0xDEAD0008u, "unhandled COM method");
}

void com_hle_print_stats(void) {
    if (!(ra2_log_mask & (RA2_LOG_STATS | RA2_LOG_IAT))) return;
    fprintf(stderr, "=== COM HLE Stats ===\n");
    fprintf(stderr, "  IBlowfish: keys=%llu decrypt_blocks=%llu encrypt_blocks=%llu\n",
            (unsigned long long)g_bf_keys, (unsigned long long)g_bf_dec_blocks, (unsigned long long)g_bf_enc_blocks);
    fprintf(stderr, "  DirectDraw: dd_calls=%llu surface_locks=%llu presents=%llu dirty_marks=%llu\n",
            (unsigned long long)g_dd_calls, (unsigned long long)g_dds_locks, (unsigned long long)g_dds_presents, (unsigned long long)g_dds_dirty_marks);
    fprintf(stderr, "  DirectSound: ds_calls=%llu buffer_locks=%llu\n",
            (unsigned long long)g_ds_calls, (unsigned long long)g_dsb_locks);
}
