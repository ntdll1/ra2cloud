#ifndef RA2_AOT_H
#define RA2_AOT_H

/*
 * RA2 AOT 库入口（ra2-aot 实现）。
 *
 * 调用约定：
 *  - 宿主先调用 ra2_hal_init()，再在一条专用线程（栈 >= 8 MB）上阻塞调用
 *    ra2_aot_run()。
 *  - ra2_aot_run() 不初始化、不关闭 HAL，也不启动 SDL2。宿主通过静态链接的
 *    libra2_ipad_hal.a 拉取/推送：ra2_video_acquire_frame() /
 *    ra2_video_release_frame()、ra2_audio_render_frames()、ra2_input_*。
 *  - 游戏自行退出，或宿主从其他线程调用 ra2_aot_request_stop() 后，
 *    ra2_aot_run() 返回；返回前释放 guest arena。
 *  - 每次返回前会完整回收 guest arena、句柄、套接字、协程栈与 HAL 音频缓冲，
 *    支持同一进程顺序连续多次调用 ra2_aot_run()；并发重入返回
 *    RA2_AOT_ERR_ALREADY_RUN。
 *
 * 默认命令行（command_line == NULL 时）："gamemd-spawn.exe -SPAWN"
 * （已由 ra2-aot 确认）。
 */

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ra2_aot_config {
    uint32_t    struct_size;    /* sizeof(ra2_aot_config_t)，用于版本兼容 */
    const char *game_dir;       /* 游戏资源目录（可为只读），如 .../HTRA2Game */
    const char *baked_dir;      /* gamemd_baked.bin / htesport_baked.bin 所在目录 */
    const char *user_dir;       /* 可写目录：RA2MD.INI、spawn.ini、stats.dmp、存档；
                                   NULL 时回退到 game_dir。
                                   读取先找 user_dir，找不到再找 game_dir；
                                   所有写入落到 user_dir；baked_dir 只读。
                                   iPad：Library/Application Support/RA2/ */
    const char *command_line;   /* NULL 时使用默认 "gamemd-spawn.exe -SPAWN" */
    uint32_t    video_width;    /* 宿主选定的内部分辨率，0 表示保持 HAL 当前模式 */
    uint32_t    video_height;
    uint32_t    flags;          /* 保留，v1 置 0 */
} ra2_aot_config_t;

/* 返回值：>= 0 为 guest 退出码；负值为宿主侧错误。 */
#define RA2_AOT_ERR_BAD_CONFIG   (-1)  /* cfg 为 NULL、struct_size 不符或必填字段缺失 */
#define RA2_AOT_ERR_ALREADY_RUN  (-2)  /* 已有另一场 ra2_aot_run() 正在运行（并发重入） */
#define RA2_AOT_ERR_ARENA        (-3)  /* 4 GB guest arena 映射失败 */
#define RA2_AOT_ERR_BAKED        (-4)  /* baked 镜像加载失败 */
#define RA2_AOT_ERR_GUEST_FATAL  (-5)  /* guest 致命错误 */

int ra2_aot_run(const ra2_aot_config_t *cfg);

/* 线程安全：可从任意线程调用，请求正在运行的 ra2_aot_run() 尽快返回。 */
void ra2_aot_request_stop(int32_t exit_code);

/* 线程安全、只读：读取运行中 guest 的 32 位小端值（如 0xA8ED84 = CurrentFrame）。
 * 无运行中的 ra2_aot_run() 时返回 0。不加锁，读到的是某一瞬间的值，仅供诊断/心跳。 */
uint32_t ra2_aot_peek_u32(uint32_t va);

/* ---- Cursor display state (for the host to draw a pointer) --------------
 * Read-only snapshot of the Win32 cursor state. Display only: nothing the
 * host does with it feeds back into the game.
 *
 *   handle        current cursor handle set by SetCursor (0 = NULL cursor).
 *                 Starts as the IDC_ARROW handle on each run.
 *   show_count    ShowCursor display count (same value ShowCursor returns).
 *   idc           standard cursor resource id of the current handle
 *                 (IDC_ARROW = 32512, IDC_WAIT = 32514, ...), 0 if the handle
 *                 is unknown or was loaded from a named resource.
 *   x, y          cursor position in game coordinates, same as GetCursorPos.
 *   win32_visible 1 if show_count >= 0 and handle != 0.
 *   visible       win32_visible, and the last input device is a mouse /
 *                 trackpad. The device comes from the hook installed with
 *                 ra2_aot_set_pointer_device_hook(); if none is installed it
 *                 comes from the weak HAL symbol ra2_input_get_last_device()
 *                 when the linked HAL provides it, otherwise it is treated as
 *                 a mouse.
 *
 * When the game draws its own cursor it usually lowers ShowCursor below 0, so
 * a host that draws a pointer only while visible should avoid a double cursor
 * (unverified).
 *
 * Thread safety: may be called from any thread. handle/show_count/idc are read
 * under an internal lock, the position under the HAL input lock; the fields
 * are not one atomic snapshot. out->struct_size may be 0 or sizeof(*out). */
typedef struct ra2_cursor_state {
    uint32_t struct_size;
    uint32_t handle;
    int32_t  show_count;
    uint32_t idc;
    int32_t  x;
    int32_t  y;
    uint32_t win32_visible;
    uint32_t visible;
} ra2_cursor_state_t;

void ra2_cursor_get_state(ra2_cursor_state_t *out);

/* Hook for the HAL "last input device" state (ra2-hal wip/hal-pointer-mode:
 * ra2_input_get_last_device()). Return nonzero for mouse/trackpad, 0 for touch.
 * The hook may be called from any thread and must not call back into the
 * runtime. NULL (default) = use the weak HAL symbol if present, else mouse. Only affects
 * ra2_cursor_get_state().visible. */
typedef int (*ra2_aot_pointer_device_fn)(void);
void ra2_aot_set_pointer_device_hook(ra2_aot_pointer_device_fn fn);

/* Synthetic WM_NCHITTEST / WM_SETCURSOR before mouse messages: 1 = on
 * (default), 0 = off. Same switch as env RA2_SYNTH_SETCURSOR=0. */
void ra2_cursor_set_synth_messages(int enabled);

#ifdef __cplusplus
}
#endif

#endif /* RA2_AOT_H */
