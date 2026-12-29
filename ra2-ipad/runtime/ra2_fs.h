#ifndef RA2_FS_H
#define RA2_FS_H
#include <stddef.h>

/* Host-side directory overlay used by the Win32 file HLE.
 * Reads look in user_dir first, then game_dir. Writes always land in user_dir.
 * user_dir NULL/empty => user_dir = game_dir. game_dir NULL/empty => "." (cwd). */
void ra2_fs_set_dirs(const char *game_dir, const char *user_dir);
const char *ra2_fs_game_dir(void);
const char *ra2_fs_user_dir(void);
int ra2_fs_overlay_active(void);

/* Windows path -> guest-relative path (strip drive, leading HTRA2Game, "./"). */
void ra2_fs_guest_rel(const char *win_path, char *out, size_t out_sz);

/* Resolve for reading: user_dir copy if present, else game_dir copy, else the
 * game_dir path (so the caller reports not found). Case-insensitive lookup. */
void ra2_fs_resolve_read(const char *win_path, char *out, size_t out_sz);

/* Resolve for writing: always the user_dir path. If copy_up and the file only
 * exists in game_dir, copy it into user_dir first (overlay copy-up). */
void ra2_fs_resolve_write(const char *win_path, int copy_up, char *out, size_t out_sz);

/* Directory of a guest path for enumeration: returns user_dir dir if it exists,
 * otherwise game_dir dir. *alt gets the other root's dir (or "" ). */
void ra2_fs_resolve_dir(const char *dir_rel, char *primary, size_t psz, char *alt, size_t asz);

#endif
