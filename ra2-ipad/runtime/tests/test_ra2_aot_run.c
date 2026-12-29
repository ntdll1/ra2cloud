#define _GNU_SOURCE
#include "ra2_aot.h"
#include "ra2_fs.h"
#include "../ipad/ra2_hal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>

static int fails = 0;
#define CHECK(cond, ...) do { if (cond) { printf("  ok: " __VA_ARGS__); printf("\n"); } else { fails++; printf("  FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

static void write_text(const char *p, const char *s) { FILE *f = fopen(p, "wb"); fputs(s, f); fclose(f); }
static int read_text(const char *p, char *out, size_t n) { FILE *f = fopen(p, "rb"); if (!f) return -1; size_t r = fread(out, 1, n - 1, f); out[r] = 0; fclose(f); return 0; }
static int exists(const char *p) { struct stat st; return stat(p, &st) == 0; }

static void test_overlay(void) {
    printf("[overlay]\n");
    system("rm -rf /tmp/ra2ut && mkdir -p /tmp/ra2ut/game/Maps /tmp/ra2ut/user");
    write_text("/tmp/ra2ut/game/spawn.ini", "game-spawn");
    write_text("/tmp/ra2ut/game/RA2MD.INI", "game-ini");
    write_text("/tmp/ra2ut/game/Maps/a.map", "map");
    ra2_fs_set_dirs("/tmp/ra2ut/game", "/tmp/ra2ut/user");
    CHECK(ra2_fs_overlay_active(), "overlay active");
    char out[1024], buf[64];
    ra2_fs_resolve_read("spawn.ini", out, sizeof(out));
    CHECK(strcmp(out, "/tmp/ra2ut/game/spawn.ini") == 0, "read falls back to game_dir: %s", out);
    ra2_fs_resolve_read("C:\\HTRA2Game\\SPAWN.INI", out, sizeof(out));
    CHECK(strcmp(out, "/tmp/ra2ut/game/spawn.ini") == 0, "case-insensitive + drive prefix: %s", out);

    /* write new file */
    ra2_fs_resolve_write("stats.dmp", 0, out, sizeof(out));
    CHECK(strcmp(out, "/tmp/ra2ut/user/stats.dmp") == 0, "write path in user_dir: %s", out);
    write_text(out, "stats");
    CHECK(!exists("/tmp/ra2ut/game/stats.dmp"), "game_dir untouched by write");

    /* copy-up on write-open of existing game file */
    ra2_fs_resolve_write("RA2MD.INI", 1, out, sizeof(out));
    CHECK(strcmp(out, "/tmp/ra2ut/user/RA2MD.INI") == 0, "copy-up target in user_dir: %s", out);
    CHECK(read_text(out, buf, sizeof(buf)) == 0 && strcmp(buf, "game-ini") == 0, "copy-up preserved content: %s", buf);
    write_text(out, "user-ini");
    CHECK(read_text("/tmp/ra2ut/game/RA2MD.INI", buf, sizeof(buf)) == 0 && strcmp(buf, "game-ini") == 0, "game_dir copy unchanged");
    ra2_fs_resolve_read("ra2md.ini", out, sizeof(out));
    CHECK(strcmp(out, "/tmp/ra2ut/user/RA2MD.INI") == 0, "read prefers user_dir: %s", out);

    /* spawn.ini only in user dir */
    write_text("/tmp/ra2ut/user/spawn.ini", "user-spawn");
    ra2_fs_resolve_read("spawn.ini", out, sizeof(out));
    CHECK(read_text(out, buf, sizeof(buf)) == 0 && strcmp(buf, "user-spawn") == 0, "user spawn.ini wins: %s", out);

    /* subdir write creates parent in user_dir */
    ra2_fs_resolve_write("Saved Games\\x.sav", 0, out, sizeof(out));
    CHECK(strcmp(out, "/tmp/ra2ut/user/Saved Games/x.sav") == 0 && exists("/tmp/ra2ut/user/Saved Games"), "subdir created in user_dir: %s", out);

    /* dir enumeration overlay */
    char prim[1024], alt[1024];
    ra2_fs_resolve_dir(".", prim, sizeof(prim), alt, sizeof(alt));
    CHECK(strcmp(prim, "/tmp/ra2ut/user") == 0 && strcmp(alt, "/tmp/ra2ut/game") == 0, "dir union: %s + %s", prim, alt);
    ra2_fs_resolve_dir("Maps", prim, sizeof(prim), alt, sizeof(alt));
    CHECK(strcmp(prim, "/tmp/ra2ut/game/Maps") == 0 && alt[0] == 0, "dir only in game_dir: %s", prim);

    /* user_dir NULL => game_dir */
    ra2_fs_set_dirs("/tmp/ra2ut/game", NULL);
    CHECK(!ra2_fs_overlay_active(), "NULL user_dir falls back to game_dir");
    ra2_fs_resolve_write("stats2.dmp", 0, out, sizeof(out));
    CHECK(strcmp(out, "/tmp/ra2ut/game/stats2.dmp") == 0, "write goes to game_dir when no user_dir: %s", out);
}

int main(void) {
    test_overlay();

    printf("[run errors]\n");
    ra2_hal_config_t hc;
    ra2_hal_default_config(&hc);
    ra2_hal_init(&hc);

    ra2_aot_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    int rc = ra2_aot_run(NULL);
    CHECK(rc == RA2_AOT_ERR_BAD_CONFIG, "NULL cfg -> %d", rc);
    cfg.struct_size = 4;
    cfg.game_dir = "/tmp/ra2ut/game";
    cfg.baked_dir = "/tmp/ra2ut/nobaked";
    rc = ra2_aot_run(&cfg);
    CHECK(rc == RA2_AOT_ERR_BAD_CONFIG, "bad struct_size -> %d", rc);
    cfg.struct_size = sizeof(cfg);
    cfg.game_dir = NULL;
    rc = ra2_aot_run(&cfg);
    CHECK(rc == RA2_AOT_ERR_BAD_CONFIG, "missing game_dir -> %d", rc);
    cfg.game_dir = "/tmp/ra2ut/game";
    cfg.baked_dir = NULL;
    rc = ra2_aot_run(&cfg);
    CHECK(rc == RA2_AOT_ERR_BAD_CONFIG, "missing baked_dir -> %d", rc);

    cfg.baked_dir = "/tmp/ra2ut/nobaked";
    rc = ra2_aot_run(&cfg);
    CHECK(rc == RA2_AOT_ERR_BAKED, "missing baked dir -> %d", rc);

    /* error path releases active-run guard so a retry returns -4, not -2 */
    rc = ra2_aot_run(&cfg);
    CHECK(rc == RA2_AOT_ERR_BAKED, "second missing baked dir -> %d", rc);

    printf(fails ? "UNIT FAILED (%d)\n" : "UNIT PASSED\n", fails);
    return fails ? 1 : 0;
}
