/* Self-test for runtime/ra2_bridge_client.[ch] against mock_lobby_harness.py.
 *
 * usage: test_bridge_client <port> <out_dir> [token] [normal|missing|empty]
 *   normal  (default) write a 2416-byte dummy stats.dmp, expect RA2_BRIDGE_OK
 *   missing           do not create stats.dmp, expect RA2_BRIDGE_NO_STATS
 *   empty             create a zero-byte stats.dmp, expect RA2_BRIDGE_NO_STATS
 *
 * Exit status: 0 if the observed return code matches the expectation, 1 otherwise.
 */
#include <stdlib.h>
#include "../runtime/ra2_bridge_client.h"
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: %s <port> <out_dir> [token] [normal|missing|empty]\n", argv[0]);
        return 2;
    }
    const char *mode = "normal";
    const char *token = "";
    if (argc >= 4) {
        if (!strcmp(argv[3], "normal") || !strcmp(argv[3], "missing") || !strcmp(argv[3], "empty"))
            mode = argv[3];
        else
            token = argv[3];
    }
    if (argc >= 5) mode = argv[4];

    ra2_bridge_cfg_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    snprintf(cfg.host, sizeof(cfg.host), "127.0.0.1");
    cfg.port = atoi(argv[1]);
    snprintf(cfg.token, sizeof(cfg.token), "%s", token);

    ra2_launch_job_t job;
    int r = ra2_bridge_poll_launch(&cfg, 5, argv[2], &job);
    if (r != 1) {
        fprintf(stderr, "poll_launch failed: %d\n", r);
        return 1;
    }
    printf("POLL OK job_id=%s cmd=%s files_written=%d\n", job.job_id, job.cmd, job.files_written);

    char sp[512];
    snprintf(sp, sizeof(sp), "%s/stats.dmp", argv[2]);
    remove(sp);
    if (!strcmp(mode, "normal")) {
        /* Dummy stats.dmp matching the real 2416-byte size. */
        FILE *f = fopen(sp, "wb");
        if (!f) return 1;
        for (int i = 0; i < 2416; i++) fputc((i * 31) & 0xFF, f);
        fclose(f);
    } else if (!strcmp(mode, "empty")) {
        FILE *f = fopen(sp, "wb");
        if (!f) return 1;
        fclose(f);
    }

    int expect = !strcmp(mode, "normal") ? RA2_BRIDGE_OK : RA2_BRIDGE_NO_STATS;
    int rc = ra2_bridge_post_done(&cfg, job.job_id, 0, argv[2]);
    if (rc != expect) {
        fprintf(stderr, "post_done mode=%s returned %d, expected %d\n", mode, rc, expect);
        return 1;
    }
    if (rc == RA2_BRIDGE_OK)
        printf("DONE OK job_id=%s\n", job.job_id);
    else
        printf("DONE NO_STATS job_id=%s (reported, flagged as missing stats)\n", job.job_id);
    return 0;
}
