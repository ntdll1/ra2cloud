#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

static void log_bink(const char *msg) {
    FILE *f = fopen("Z:\\workspace\\ra2ol\\decouple\\binkw64_shim.log", "a");
    if (!f) return;
    SYSTEMTIME st;
    GetLocalTime(&st);
    fprintf(f, "[%04d-%02d-%02d %02d:%02d:%02d] pid=%lu %s\n",
            st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond,
            (unsigned long)GetCurrentProcessId(), msg);
    fclose(f);
}

void WINAPI BinkCloseEx_stub(void *bink) { (void)bink; }

int WINAPI BinkCopyToBufferaEx_stub(void *bink, void *dest, int destpitch,
                                    unsigned int destheight, unsigned int destx,
                                    unsigned int desty, unsigned int flags) {
    (void)bink; (void)dest; (void)destpitch; (void)destheight;
    (void)destx; (void)desty; (void)flags;
    return 0;
}

int WINAPI BinkDDSurfaceTypeEx_stub(void *lpDDS) { (void)lpDDS; return 0; }

int WINAPI BinkDoFrameEx_stub(void *bink) { (void)bink; return 0; }

const char * WINAPI BinkGetErrorEx_stub(void) { return ""; }

void WINAPI BinkGotoaEx_stub(void *bink, unsigned int frame, int flags) {
    (void)bink; (void)frame; (void)flags;
}

void WINAPI BinkNextFrameEx_stub(void *bink) { (void)bink; }

void * WINAPI BinkOpenDirectSoundEx_stub(unsigned int param) { (void)param; return NULL; }

void * WINAPI BinkOpenEx_stub(const char *name, unsigned int flags) {
    (void)name; (void)flags;
    return NULL;
}

int WINAPI BinkPauseEx_stub(void *bink, int pause) { (void)bink; (void)pause; return 0; }

int WINAPI BinkSetSoundSystemEx_stub(void *open, unsigned int param) {
    (void)open; (void)param;
    return 1;
}

void WINAPI BinkSetVolumeEx_stub(void *bink, int volume) { (void)bink; (void)volume; }

int WINAPI BinkWaitEx_stub(void *bink) { (void)bink; return 0; }

BOOL WINAPI DllMain(HINSTANCE hinst, DWORD reason, LPVOID reserved) {
    (void)hinst; (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(hinst);
        log_bink("LOADED Wine builtin empty stub binkw64.dll (all 13 _Bink*Ex exports stubbed)");
    }
    return TRUE;
}
