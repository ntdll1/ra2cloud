#ifndef RA2_DARWIN_COMPAT_H
#define RA2_DARWIN_COMPAT_H

/*
 * Small Darwin/iOS compatibility shims for the RA2 runtime.
 *
 * Include this after the system headers that define the symbols below
 * (<sys/mman.h>, <fnmatch.h>, <sys/socket.h>, <execinfo.h>).
 * On non-Apple platforms this header does nothing.
 *
 * Not handled here: ucontext. guest_threads.c now goes through ra2_ctx.h;
 * the aarch64 assembly backend is runtime/ra2_ctx_aarch64.S.
 */

#if defined(__APPLE__)

#include <sys/mman.h>

#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif

#ifndef MAP_NORESERVE
#define MAP_NORESERVE 0
#endif

/* Defensive only: define these if the SDK headers did not. */
#ifndef FNM_CASEFOLD
#define FNM_CASEFOLD 0x10
#endif

#ifndef MSG_DONTWAIT
#define MSG_DONTWAIT 0x80
#endif

/*
 * glibc provides backtrace_symbols_fd(); Darwin has backtrace_symbols()
 * but not the fd variant. Write the same lines to fd instead.
 */
#include <execinfo.h>
#include <stdlib.h>
#include <unistd.h>

static inline void ra2_darwin_backtrace_symbols_fd(void *const *buffer, int size, int fd) {
    char **symbols;
    int i;
    if (!buffer || size <= 0) return;
    symbols = backtrace_symbols(buffer, size);
    if (!symbols) return;
    for (i = 0; i < size; i++) {
        const char *line = symbols[i];
        char nl = 10;
        size_t len = 0;
        if (!line) continue;
        while (line[len]) len++;
        if (write(fd, line, len) < 0) break;
        if (write(fd, &nl, 1) < 0) break;
    }
    free(symbols);
}

#define backtrace_symbols_fd(buffer, size, fd)     ra2_darwin_backtrace_symbols_fd((buffer), (size), (fd))

#endif /* __APPLE__ */

#endif /* RA2_DARWIN_COMPAT_H */
