#include <stdlib.h>
#include "../runtime/ra2_bridge_client.h"
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: %s <port> <out_dir> [token]\n", argv[0]);
        return 2;
    }
    ra2_bridge_cfg_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    snprintf(cfg.host, sizeof(cfg.host), "127.0.0.1");
    cfg.port = atoi(argv[1]);
    if (argc >= 4) snprintf(cfg.token, sizeof(cfg.token), "%s", argv[3]);

    ra2_launch_job_t job;
    int r = ra2_bridge_poll_launch(&cfg, 5, argv[2], &job);
    if (r != 1) {
        fprintf(stderr, "poll_launch failed: %d\n", r);
        return 1;
    }
    printf("POLL OK job_id=%s cmd=%s files_written=%d\n", job.job_id, job.cmd, job.files_written);

    /* Create dummy stats.dmp matching real 2416-byte size and upload via POST /api/done */
    char sp[512];
    snprintf(sp, sizeof(sp), "%s/stats.dmp", argv[2]);
    FILE *f = fopen(sp, "wb");
    if (!f) return 1;
    for (int i = 0; i < 2416; i++) fputc((i * 31) & 0xFF, f);
    fclose(f);

    if (ra2_bridge_post_done(&cfg, job.job_id, 0, argv[2]) != 0) {
        fprintf(stderr, "post_done failed\n");
        return 1;
    }
    printf("DONE OK job_id=%s\n", job.job_id);
    return 0;
}
