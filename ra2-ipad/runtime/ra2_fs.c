#define _GNU_SOURCE
#include "ra2_fs.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

static char g_game_dir[1024] = ".";
static char g_user_dir[1024] = ".";

static void copy_dir(char *dst, size_t n, const char *src) {
    snprintf(dst, n, "%s", (src && src[0]) ? src : ".");
    size_t l = strlen(dst);
    while (l > 1 && dst[l - 1] == '/') dst[--l] = '\0';
}

void ra2_fs_set_dirs(const char *game_dir, const char *user_dir) {
    copy_dir(g_game_dir, sizeof(g_game_dir), game_dir);
    if (user_dir && user_dir[0]) copy_dir(g_user_dir, sizeof(g_user_dir), user_dir);
    else copy_dir(g_user_dir, sizeof(g_user_dir), g_game_dir);
}

const char *ra2_fs_game_dir(void) { return g_game_dir; }
const char *ra2_fs_user_dir(void) { return g_user_dir; }
int ra2_fs_overlay_active(void) { return strcmp(g_game_dir, g_user_dir) != 0; }

void ra2_fs_guest_rel(const char *win_path, char *out, size_t out_sz) {
    const char *p = win_path ? win_path : "";
    if (isalpha((unsigned char)p[0]) && p[1] == ':') {
        p += 2;
        while (*p == '\\' || *p == '/') p++;
        if (strncasecmp(p, "HTRA2Game", 9) == 0 && (p[9] == '\\' || p[9] == '/' || p[9] == '\0')) {
            p += 9;
            while (*p == '\\' || *p == '/') p++;
        }
    }
    while (p[0] == '.' && (p[1] == '\\' || p[1] == '/')) p += 2;
    size_t j = 0;
    for (; *p && j + 1 < out_sz; p++) out[j++] = (*p == '\\') ? '/' : *p;
    out[j] = '\0';
    while (j > 1 && out[j - 1] == '/') out[--j] = '\0';
    if (j == 0) snprintf(out, out_sz, ".");
}

static void join_path(char *out, size_t n, const char *root, const char *rel) {
    if (rel[0] == '/') { snprintf(out, n, "%s", rel); return; }
    if (strcmp(root, ".") == 0) snprintf(out, n, "%s", rel);
    else if (strcmp(rel, ".") == 0) snprintf(out, n, "%s", root);
    else snprintf(out, n, "%s/%s", root, rel);
}

/* Case-insensitive resolution of the last component, like the old resolver. */
static int ci_resolve(const char *path, char *out, size_t out_sz) {
    struct stat st;
    if (stat(path, &st) == 0) {
        snprintf(out, out_sz, "%s", path);
        return 1;
    }
    char dir_part[1200];
    snprintf(dir_part, sizeof(dir_part), "%s", path);
    char *slash = strrchr(dir_part, '/');
    const char *base;
    if (slash) { *slash = '\0'; base = slash + 1; }
    else { snprintf(dir_part, sizeof(dir_part), "."); base = path; }
    if (!base[0]) return 0;
    DIR *d = opendir(dir_part[0] ? dir_part : "/");
    if (!d) return 0;
    struct dirent *ent;
    int found = 0;
    while ((ent = readdir(d)) != NULL) {
        if (strcasecmp(ent->d_name, base) == 0) {
            if (slash) snprintf(out, out_sz, "%s/%s", dir_part, ent->d_name);
            else snprintf(out, out_sz, "%s", ent->d_name);
            found = 1;
            break;
        }
    }
    closedir(d);
    return found;
}

static int under_root(const char *root, const char *rel, char *out, size_t n, int must_exist) {
    char joined[2400];
    join_path(joined, sizeof(joined), root, rel);
    if (ci_resolve(joined, out, n)) return 1;
    if (!must_exist) snprintf(out, n, "%s", joined);
    return 0;
}

void ra2_fs_resolve_read(const char *win_path, char *out, size_t out_sz) {
    char rel[1024];
    ra2_fs_guest_rel(win_path, rel, sizeof(rel));
    if (rel[0] == '/') {
        if (!ci_resolve(rel, out, out_sz)) snprintf(out, out_sz, "%s", rel);
        return;
    }
    if (under_root(g_user_dir, rel, out, out_sz, 1)) return;
    if (ra2_fs_overlay_active() && under_root(g_game_dir, rel, out, out_sz, 1)) return;
    under_root(ra2_fs_overlay_active() ? g_game_dir : g_user_dir, rel, out, out_sz, 0);
}

static void mkdirs_parent(const char *path) {
    char tmp[2400];
    snprintf(tmp, sizeof(tmp), "%s", path);
    char *slash = strrchr(tmp, '/');
    if (!slash) return;
    *slash = '\0';
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

static void copy_file(const char *src, const char *dst) {
    int in = open(src, O_RDONLY);
    if (in < 0) return;
    mkdirs_parent(dst);
    int out = open(dst, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (out < 0) { close(in); return; }
    char buf[65536];
    ssize_t r;
    while ((r = read(in, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < r) {
            ssize_t w = write(out, buf + off, (size_t)(r - off));
            if (w <= 0) { close(in); close(out); return; }
            off += w;
        }
    }
    close(in);
    close(out);
}

void ra2_fs_resolve_write(const char *win_path, int copy_up, char *out, size_t out_sz) {
    char rel[1024];
    ra2_fs_guest_rel(win_path, rel, sizeof(rel));
    if (rel[0] == '/') {
        snprintf(out, out_sz, "%s", rel);
        return;
    }
    int exists_user = under_root(g_user_dir, rel, out, out_sz, 1);
    if (!exists_user) {
        under_root(g_user_dir, rel, out, out_sz, 0);
        if (copy_up && ra2_fs_overlay_active()) {
            char gp[2400];
            if (under_root(g_game_dir, rel, gp, sizeof(gp), 1)) {
                struct stat st;
                if (stat(gp, &st) == 0 && S_ISREG(st.st_mode)) copy_file(gp, out);
            }
        }
        mkdirs_parent(out);
    }
}

void ra2_fs_resolve_dir(const char *dir_rel, char *primary, size_t psz, char *alt, size_t asz) {
    const char *rel = (dir_rel && dir_rel[0]) ? dir_rel : ".";
    if (alt && asz) alt[0] = '\0';
    if (rel[0] == '/') {
        if (!ci_resolve(rel, primary, psz)) snprintf(primary, psz, "%s", rel);
        return;
    }
    struct stat st;
    char up[2400];
    int user_ok = under_root(g_user_dir, rel, up, sizeof(up), 1) && stat(up, &st) == 0 && S_ISDIR(st.st_mode);
    if (!ra2_fs_overlay_active()) {
        if (user_ok) snprintf(primary, psz, "%s", up);
        else under_root(g_user_dir, rel, primary, psz, 0);
        return;
    }
    char gp[2400];
    int game_ok = under_root(g_game_dir, rel, gp, sizeof(gp), 1) && stat(gp, &st) == 0 && S_ISDIR(st.st_mode);
    if (user_ok) {
        snprintf(primary, psz, "%s", up);
        if (game_ok && alt && asz) snprintf(alt, asz, "%s", gp);
    } else if (game_ok) {
        snprintf(primary, psz, "%s", gp);
    } else {
        under_root(g_user_dir, rel, primary, psz, 0);
    }
}
