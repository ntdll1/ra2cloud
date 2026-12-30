#ifndef RA2_BRIDGE_CLIENT_H
#define RA2_BRIDGE_CLIENT_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char host[256];
    int  port;
    char token[256]; /* Optional Bearer token; empty string if none */
} ra2_bridge_cfg_t;

typedef struct {
    char job_id[128];
    char cmd[256]; /* Decoded command line, ready for the runtime (wire value is Base64). */
    int  files_written;
} ra2_launch_job_t;

/*
 * Poll GET /api/launch?timeout=<timeout_sec>.
 * On iPad, pass ra2_aot_config_t.user_dir as the directory argument.
 * Returns:
 *   1  = job received and files written into game_dir (spawn.ini, mp.dat, spawner.xdp);
 *        any stats.dmp left by an earlier match is removed
 *   0  = 204 No Content (no job yet)
 *  -1  = transport / HTTP / parse / IO error
 */
int ra2_bridge_poll_launch(
    const ra2_bridge_cfg_t *cfg,
    int timeout_sec,
    const char *game_dir,
    ra2_launch_job_t *out_job);

/* Return codes of ra2_bridge_post_done(). */
#define RA2_BRIDGE_OK        0   /* HTTP 200 and a non-empty stats.dmp was sent */
#define RA2_BRIDGE_ERR      -1   /* transport / HTTP / IO error */
#define RA2_BRIDGE_NO_STATS -2   /* HTTP 200, but stats.dmp was missing or empty */

/*
 * Report match completion via POST /api/done/<job_id>.
 * Reads <game_dir>/stats.dmp if present and sends it base64-encoded in the
 * JSON field "stats_dmp".
 * Returns RA2_BRIDGE_OK, RA2_BRIDGE_ERR or RA2_BRIDGE_NO_STATS (see above).
 * On iPad, pass ra2_aot_config_t.user_dir as the directory argument.
 */
int ra2_bridge_post_done(
    const ra2_bridge_cfg_t *cfg,
    const char *job_id,
    int exit_code,
    const char *game_dir);

#ifdef __cplusplus
}
#endif

#endif /* RA2_BRIDGE_CLIENT_H */
