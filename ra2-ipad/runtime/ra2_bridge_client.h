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
    char cmd[256];
    int  files_written;
} ra2_launch_job_t;

/*
 * Poll GET /api/launch?timeout=<timeout_sec>.
 * Returns:
 *   1  = job received and files written into game_dir (spawn.ini, mp.dat, spawner.xdp)
 *   0  = 204 No Content (no job yet)
 *  -1  = transport / HTTP / parse / IO error
 */
int ra2_bridge_poll_launch(
    const ra2_bridge_cfg_t *cfg,
    int timeout_sec,
    const char *game_dir,
    ra2_launch_job_t *out_job);

/*
 * Report match completion via POST /api/done/<job_id>.
 * Reads <game_dir>/stats.dmp if present and sends base64-encoded payload.
 * Returns 0 on HTTP 200 OK, -1 on error.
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
