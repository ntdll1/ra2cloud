/* Edge-case driver for runtime/ra2_bridge_client.[ch].
 *
 * usage: test_bridge_edge_client <host> <port> <token> <dir> <op> [args...]
 *   poll <timeout_sec>          -> prints "poll=<rc>" (1 job, 0 = 204, -1 error)
 *   done <job_id> <exit_code>   -> prints "done=<rc>"
 *   cycle <timeout_sec> <exit_code>
 *                               -> poll one job, write a dummy stats.dmp, post done;
 *                                  prints "cycle job_id=<id> files=<n> done=<rc>"
 *
 * Exit status: 0 when the operation ran (result is on stdout), 2 on usage error.
 * A crash (e.g. SIGPIPE) shows up as a non-zero exit status / signal.
 */
#include "../runtime/ra2_bridge_client.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void write_stats(const char *dir) {
    char sp[1024];
    snprintf(sp, sizeof(sp), "%s/stats.dmp", dir);
    FILE *f = fopen(sp, "wb");
    if (!f) return;
    for (int i = 0; i < 1716; i++) fputc((i * 17) & 0xFF, f);
    fclose(f);
}

int main(int argc, char **argv) {
    if (argc < 6) {
        fprintf(stderr, "usage: %s <host> <port> <token> <dir> <op> [args...]\n", argv[0]);
        return 2;
    }
    ra2_bridge_cfg_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    snprintf(cfg.host, sizeof(cfg.host), "%s", argv[1]);
    cfg.port = atoi(argv[2]);
    snprintf(cfg.token, sizeof(cfg.token), "%s", argv[3]);
    const char *dir = argv[4];
    const char *op = argv[5];

    if (!strcmp(op, "poll")) {
        ra2_launch_job_t job;
        int t = argc >= 7 ? atoi(argv[6]) : 5;
        int rc = ra2_bridge_poll_launch(&cfg, t, dir, &job);
        printf("poll=%d job_id=%s files=%d\n", rc, job.job_id, job.files_written);
        return 0;
    }
    if (!strcmp(op, "pollcmd")) {
        ra2_launch_job_t job;
        int rc = ra2_bridge_poll_launch(&cfg, 2, dir, &job);
        printf("poll=%d cmdhex=", rc);
        for (size_t i = 0; job.cmd[i]; i++) printf("%02x", (unsigned char)job.cmd[i]);
        printf("\n");
        return 0;
    }
    if (!strcmp(op, "done") && argc >= 8) {
        int rc = ra2_bridge_post_done(&cfg, argv[6], atoi(argv[7]), dir);
        printf("done=%d\n", rc);
        return 0;
    }
    if (!strcmp(op, "cycle") && argc >= 8) {
        ra2_launch_job_t job;
        int rc = ra2_bridge_poll_launch(&cfg, atoi(argv[6]), dir, &job);
        if (rc != 1) {
            printf("cycle poll=%d\n", rc);
            return 0;
        }
        write_stats(dir);
        int d = ra2_bridge_post_done(&cfg, job.job_id, atoi(argv[7]), dir);
        printf("cycle job_id=%s files=%d done=%d\n", job.job_id, job.files_written, d);
        return 0;
    }
    fprintf(stderr, "bad op\n");
    return 2;
}
