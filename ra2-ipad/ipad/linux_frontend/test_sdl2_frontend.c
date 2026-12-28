#include "ra2_linux_sdl2.h"
#include "../ra2_hal.h"

#include <SDL2/SDL.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
    ra2_hal_config_t hcfg;
    ra2_hal_default_config(&hcfg);
    hcfg.video_width = 320;
    hcfg.video_height = 240;
    hcfg.video_format = RA2_PIXFMT_RGB565;
    assert(ra2_hal_init(&hcfg) == 0);

    ra2_linux_sdl2_config_t scfg;
    ra2_linux_sdl2_default_config(&scfg);
    scfg.window_width = 640;
    scfg.window_height = 480;
    scfg.dump_first_ppm = "/tmp/ra2_sdl2_smoke.ppm";
    assert(ra2_linux_sdl2_start(&scfg) == 0);

    /* 1. Render a red RGB565 frame into HAL and present */
    ra2_surface_lock_t lock;
    assert(ra2_video_lock(&lock) == 0);
    uint16_t *px = (uint16_t *)lock.pixels;
    for (uint32_t i = 0; i < lock.width * lock.height; ++i) {
        px[i] = 0xF800u; /* pure red in RGB565 */
    }
    ra2_video_unlock(NULL);
    assert(ra2_video_present() == 0);

    /* 2. Push synthetic SDL mouse & keyboard events and poll */
    SDL_Event mev;
    memset(&mev, 0, sizeof(mev));
    mev.type = SDL_MOUSEBUTTONDOWN;
    mev.button.button = SDL_BUTTON_LEFT;
    mev.button.x = 320; /* center of 640x480 -> (160, 120) in 320x240 */
    mev.button.y = 240;
    SDL_PushEvent(&mev);

    SDL_Event kev;
    memset(&kev, 0, sizeof(kev));
    kev.type = SDL_KEYDOWN;
    kev.key.keysym.scancode = SDL_SCANCODE_A;
    kev.key.keysym.sym = SDLK_a;
    SDL_PushEvent(&kev);

    assert(ra2_linux_sdl2_poll() == true);
    assert(ra2_linux_sdl2_presented_frames() == 1);

    /* 3. Verify Win32 message queue received translated events */
    bool saw_lmb = false;
    bool saw_key_a = false;
    ra2_win32_msg_t msg;
    while (ra2_input_pop_message(&msg)) {
        if (msg.msg == RA2_WM_LBUTTONDOWN) {
            saw_lmb = true;
            assert(msg.pt_x == 160 && msg.pt_y == 120);
        } else if (msg.msg == RA2_WM_KEYDOWN && msg.wparam == 'A') {
            saw_key_a = true;
        }
    }
    assert(saw_lmb);
    assert(saw_key_a);
    assert((ra2_input_get_async_key_state('A') & (int16_t)0x8000) != 0);

    /* 4. Verify PPM dump exists and has P6 header */
    FILE *fp = fopen("/tmp/ra2_sdl2_smoke.ppm", "rb");
    assert(fp != NULL);
    char hdr[32] = {0};
    assert(fread(hdr, 1, 15, fp) == 15);
    assert(strncmp(hdr, "P6\n320 240\n255\n", 15) == 0);
    fclose(fp);
    remove("/tmp/ra2_sdl2_smoke.ppm");

    ra2_linux_sdl2_stop();
    ra2_hal_shutdown();
    printf("[PASS] test_sdl2_frontend\n");
    return 0;
}
