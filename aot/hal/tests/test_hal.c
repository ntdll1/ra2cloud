#define _POSIX_C_SOURCE 200809L
#include "ra2_hal.h"
#include "ra2_bridge_client.h"

#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int g_tests_passed = 0;

#define RUN_TEST(fn) do {     printf("[RUN ] %s\n", #fn);     fn();     g_tests_passed++;     printf("[PASS] %s\n", #fn); } while (0)

typedef struct {
    int      call_count;
    uint64_t last_seq;
    uint8_t  sample_px[4];
} present_capture_t;

static void on_present(const ra2_frame_view_t *frame, void *user_data) {
    present_capture_t *cap = (present_capture_t *)user_data;
    cap->call_count++;
    cap->last_seq = frame->frame_seq;
    if (frame->bgra_pixels && frame->width > 0 && frame->height > 0) {
        memcpy(cap->sample_px, frame->bgra_pixels, 4);
    }
}

static void test_video_formats_and_present(void) {
    present_capture_t cap;
    memset(&cap, 0, sizeof(cap));

    ra2_hal_config_t cfg;
    ra2_hal_default_config(&cfg);
    cfg.video_width       = 64;
    cfg.video_height      = 48;
    cfg.video_format      = RA2_PIXFMT_RGB565;
    cfg.present_cb        = on_present;
    cfg.present_user_data = &cap;

    assert(ra2_hal_init(&cfg) == 0);
    assert(ra2_hal_is_initialized());

    /* 1) RGB565 conversion: pure red (0xF800), pure green (0x07E0), pure blue (0x001F) */
    ra2_surface_lock_t lock;
    assert(ra2_video_lock(&lock) == 0);
    assert(lock.width == 64 && lock.height == 48 && lock.pitch == 128);
    uint16_t *p16 = (uint16_t *)lock.pixels;
    p16[0] = 0xF800u; /* R=31, G=0,  B=0  -> BGRA = [0, 0, 255, 255] */
    p16[1] = 0x07E0u; /* R=0,  G=63, B=0  -> BGRA = [0, 255, 0, 255] */
    p16[2] = 0x001Fu; /* R=0,  G=0,  B=31 -> BGRA = [255, 0, 0, 255] */
    ra2_rect_t dirty = { 0, 0, 4, 1 };
    ra2_video_unlock(&dirty);

    assert(ra2_video_present() == 0);
    assert(cap.call_count == 1);
    assert(cap.last_seq == 1);
    assert(cap.sample_px[0] == 0 && cap.sample_px[1] == 0 && cap.sample_px[2] == 255 && cap.sample_px[3] == 255);

    ra2_frame_view_t view;
    assert(ra2_video_acquire_frame(&view));
    assert(view.frame_seq == 1);
    /* pixel 1 = green */
    assert(view.bgra_pixels[4] == 0 && view.bgra_pixels[5] == 255 && view.bgra_pixels[6] == 0 && view.bgra_pixels[7] == 255);
    /* pixel 2 = blue */
    assert(view.bgra_pixels[8] == 255 && view.bgra_pixels[9] == 0 && view.bgra_pixels[10] == 0 && view.bgra_pixels[11] == 255);
    ra2_video_release_frame();

    /* 2) BGRA8888 mode */
    assert(ra2_video_set_mode(32, 32, RA2_PIXFMT_BGRA8888) == 0);
    assert(ra2_video_lock(&lock) == 0);
    uint8_t *p32 = (uint8_t *)lock.pixels;
    p32[0] = 10; p32[1] = 20; p32[2] = 30; p32[3] = 255;
    ra2_video_unlock(NULL);
    assert(ra2_video_present() == 0);
    assert(cap.sample_px[0] == 10 && cap.sample_px[1] == 20 && cap.sample_px[2] == 30 && cap.sample_px[3] == 255);

    /* 3) INDEX8 paletted mode */
    assert(ra2_video_set_mode(16, 16, RA2_PIXFMT_INDEX8) == 0);
    uint8_t pal_rgba[4] = { 0xAB, 0xCD, 0xEF, 0x00 }; /* R=0xAB, G=0xCD, B=0xEF */
    ra2_video_set_palette_rgb(42, 1, pal_rgba);
    assert(ra2_video_lock(&lock) == 0);
    ((uint8_t *)lock.pixels)[0] = 42;
    ra2_video_unlock(NULL);
    assert(ra2_video_present() == 0);
    assert(cap.sample_px[0] == 0xEF && cap.sample_px[1] == 0xCD && cap.sample_px[2] == 0xAB && cap.sample_px[3] == 0xFF);

    ra2_hal_shutdown();
}

static void test_video_coordinate_mapping(void) {
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);

    /* iPad Pro 11" landscape: 1194 x 834 logical points; 800x600 aspect-fit -> scale = 834/600 = 1.39 -> fit_w = 1112, fit_x = 41 */
    ra2_viewport_t vp = { 1194.0f, 834.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);

    int32_t gx = -1, gy = -1;
    /* Left letterbox bar -> outside, clamped to x=0 */
    bool inside = ra2_video_screen_to_game(10.0f, 417.0f, &gx, &gy);
    assert(!inside);
    assert(gx == 0);
    assert(gy == 300);

    /* Center of screen -> (400, 300) */
    inside = ra2_video_screen_to_game(597.0f, 417.0f, &gx, &gy);
    assert(inside);
    assert(gx == 400 && gy == 300);

    /* Zoom 2x + pan right (+0.25 -> max allowed at 2x zoom): center now maps to u = 0.5 + 0.25 = 0.75 -> gx = 600 */
    ra2_video_adjust_zoom_pan(2.0f, 0.25f, -0.25f);
    inside = ra2_video_screen_to_game(597.0f, 417.0f, &gx, &gy);
    assert(inside);
    assert(gx == 600 && gy == 150);

    /* Over-panning gets clamped to +/- 0.25 at zoom 2x */
    ra2_video_adjust_zoom_pan(1.0f, 5.0f, 5.0f);
    ra2_video_get_viewport(&vp);
    assert(fabsf(vp.pan_x - 0.25f) < 1e-4f);
    assert(fabsf(vp.pan_y - 0.25f) < 1e-4f);

    ra2_video_shutdown();
}

static void test_audio_mixing_resampling_and_clamping(void) {
    assert(ra2_audio_init(44100) == 0);

    /* Voice 1: 22050 Hz mono 16-bit looping constant +10000 */
    ra2_audio_desc_t d1 = { 22050, 1, 16, 220 * 2 };
    ra2_audio_buf_t b1 = ra2_audio_create_buffer(&d1);
    assert(b1 >= 0);
    int16_t pcm1[220];
    for (int i = 0; i < 220; ++i) pcm1[i] = 10000;
    /* Write with ring-buffer wrap around offset 200 */
    assert(ra2_audio_write(b1, 200, pcm1, sizeof(pcm1)) == 0);
    assert(ra2_audio_play(b1, RA2_AUDIO_PLAY_LOOPING) == 0);
    assert((ra2_audio_get_status(b1) & (RA2_AUDIO_STATUS_PLAYING | RA2_AUDIO_STATUS_LOOPING)) ==
           (RA2_AUDIO_STATUS_PLAYING | RA2_AUDIO_STATUS_LOOPING));

    /* Voice 2: 44100 Hz stereo 16-bit one-shot (+5000 L, -5000 R), panned hard left (-10000 -> R muted) */
    ra2_audio_desc_t d2 = { 44100, 2, 16, 64 * 4 };
    ra2_audio_buf_t b2 = ra2_audio_create_buffer(&d2);
    assert(b2 >= 0);
    int16_t pcm2[64 * 2];
    for (int i = 0; i < 64; ++i) {
        pcm2[i * 2]     = 5000;
        pcm2[i * 2 + 1] = -5000;
    }
    assert(ra2_audio_write(b2, 0, pcm2, sizeof(pcm2)) == 0);
    assert(ra2_audio_set_pan(b2, RA2_AUDIO_PAN_LEFT) == 0);
    assert(ra2_audio_play(b2, 0) == 0);

    int16_t out[128 * 2];
    ra2_audio_render_frames(out, 128);

    /* First 64 frames: L = 10000 + 5000 = 15000, R = 10000 + 0 = 10000 */
    assert(abs(out[0] - 15000) <= 2);
    assert(abs(out[1] - 10000) <= 2);
    /* After 64 frames, voice 2 finished one-shot, only voice 1 remains: L=10000, R=10000 */
    assert(abs(out[100 * 2]     - 10000) <= 2);
    assert(abs(out[100 * 2 + 1] - 10000) <= 2);
    assert(ra2_audio_get_status(b2) == 0u);
    /* Voice 1 still looping */
    assert((ra2_audio_get_status(b1) & RA2_AUDIO_STATUS_PLAYING) != 0u);

    /* Cursor wrap-around check on looping voice 1 (render 500 frames @ 44100 = 250 frames @ 22050 > 220) */
    int16_t out2[500 * 2];
    ra2_audio_render_frames(out2, 500);
    uint32_t play_c = 0, write_c = 0;
    assert(ra2_audio_get_position(b1, &play_c, &write_c) == 0);
    assert(play_c < d1.buffer_bytes && write_c < d1.buffer_bytes);

    /* Saturation clamping test: add two loud voices (+30000 each) -> clamps to 32767 */
    ra2_audio_desc_t d3 = { 44100, 1, 16, 64 * 2 };
    ra2_audio_buf_t b3 = ra2_audio_create_buffer(&d3);
    int16_t loud[64];
    for (int i = 0; i < 64; ++i) loud[i] = 30000;
    assert(ra2_audio_write(b3, 0, loud, sizeof(loud)) == 0);
    assert(ra2_audio_play(b3, 0) == 0);
    ra2_audio_render_frames(out, 32);
    assert(out[0] == 32767 && out[1] == 32767);

    /* Volume attenuation test: -600 hundredths dB (~0.5x) on b1 */
    assert(ra2_audio_set_volume(b1, -602) == 0);
    ra2_audio_stop(b3);
    ra2_audio_render_frames(out, 16);
    assert(abs(out[0] - 5000) <= 50);

    ra2_audio_shutdown();
}

static void assert_audio_silent(const int16_t *out, uint32_t first, uint32_t frames) {
    for (uint32_t i = first * 2u; i < frames * 2u; ++i) {
        assert(out[i] == 0);
    }
}

static void test_audio_one_shot_and_transport(void) {
    const uint32_t rates[] = { 44100u, 22050u, 32000u };
    for (size_t r = 0; r < sizeof(rates) / sizeof(rates[0]); ++r) {
        assert(ra2_audio_init(44100) == 0);
        ra2_audio_desc_t d = { rates[r], 1, 16, 8u * 2u };
        ra2_audio_buf_t b = ra2_audio_create_buffer(&d);
        assert(b >= 0);
        int16_t pcm[8];
        for (int i = 0; i < 8; ++i) pcm[i] = (int16_t)(1000 * (i + 1));
        assert(ra2_audio_write(b, 0, pcm, sizeof(pcm)) == 0);
        assert(ra2_audio_get_status(b) == 0u);

        int16_t out[64 * 2];
        uint32_t pc = 0, wc = 0;
        assert(ra2_audio_play(b, 0) == 0);
        assert(ra2_audio_get_status(b) == RA2_AUDIO_STATUS_PLAYING);
        ra2_audio_render_frames(out, 64);

        uint32_t expected = (8u * 44100u + rates[r] - 1u) / rates[r];
        for (uint32_t i = 0; i < expected; ++i) {
            assert(out[i * 2u] > 0);
            assert(out[i * 2u + 1u] > 0);
        }
        assert_audio_silent(out, expected, 64);
        assert(ra2_audio_get_status(b) == 0u);
        assert(ra2_audio_get_position(b, &pc, &wc) == 0);
        assert(pc == 0u);

        for (int n = 0; n < 3; ++n) {
            memset(out, 0x7f, sizeof(out));
            ra2_audio_render_frames(out, 64);
            assert_audio_silent(out, 0, 64);
            assert(ra2_audio_get_status(b) == 0u);
            assert(ra2_audio_get_position(b, &pc, &wc) == 0);
            assert(pc == 0u);
        }

        /* An explicit new Play starts the completed buffer once more. */
        assert(ra2_audio_play(b, 0) == 0);
        ra2_audio_render_frames(out, 64);
        assert(out[0] == 1000);
        assert_audio_silent(out, expected, 64);
        assert(ra2_audio_get_status(b) == 0u);
        ra2_audio_shutdown();
    }

    assert(ra2_audio_init(44100) == 0);
    ra2_audio_desc_t d = { 44100, 1, 16, 8u * 2u };
    ra2_audio_buf_t b = ra2_audio_create_buffer(&d);
    assert(b >= 0);
    int16_t pcm[8] = { 1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000 };
    assert(ra2_audio_write(b, 0, pcm, sizeof(pcm)) == 0);
    int16_t out[16 * 2];
    uint32_t pc = 0, wc = 0;

    /* Play while already playing continues from the current cursor. */
    assert(ra2_audio_play(b, 0) == 0);
    ra2_audio_render_frames(out, 3);
    assert(ra2_audio_play(b, 0) == 0);
    assert(ra2_audio_get_position(b, &pc, &wc) == 0 && pc == 6u);
    ra2_audio_render_frames(out, 1);
    assert(out[0] == 4000);

    /* Stop preserves the cursor; the next Play resumes there. */
    assert(ra2_audio_stop(b) == 0);
    assert(ra2_audio_get_status(b) == 0u);
    ra2_audio_render_frames(out, 16);
    assert_audio_silent(out, 0, 16);
    assert(ra2_audio_get_position(b, &pc, &wc) == 0 && pc == 8u);
    assert(ra2_audio_play(b, 0) == 0);
    ra2_audio_render_frames(out, 1);
    assert(out[0] == 5000);

    /* Seeking while playing does not change the playing state. */
    assert(ra2_audio_set_position(b, 12u) == 0);
    assert(ra2_audio_get_status(b) == RA2_AUDIO_STATUS_PLAYING);
    ra2_audio_render_frames(out, 1);
    assert(out[0] == 7000);

    /* The latest Play flags replace earlier ones without restarting. */
    assert(ra2_audio_play(b, RA2_AUDIO_PLAY_LOOPING) == 0);
    assert(ra2_audio_get_status(b) == (RA2_AUDIO_STATUS_PLAYING | RA2_AUDIO_STATUS_LOOPING));
    ra2_audio_render_frames(out, 2);
    assert(out[0] == 8000 && out[2] == 1000);
    assert(ra2_audio_play(b, 0) == 0);
    assert(ra2_audio_get_status(b) == RA2_AUDIO_STATUS_PLAYING);
    ra2_audio_render_frames(out, 16);
    assert(out[0] == 2000 && out[12] == 8000);
    assert_audio_silent(out, 7, 16);
    assert(ra2_audio_get_status(b) == 0u);

    /* Seeking a stopped buffer leaves it stopped. */
    assert(ra2_audio_set_position(b, 4u) == 0);
    assert(ra2_audio_get_status(b) == 0u);
    ra2_audio_render_frames(out, 16);
    assert_audio_silent(out, 0, 16);
    assert(ra2_audio_play(b, 0) == 0);
    ra2_audio_render_frames(out, 1);
    assert(out[0] == 3000);
    ra2_audio_shutdown();
}

static void test_input_touch_keyboard_and_peek(void) {
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 800.0f, 600.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    assert(ra2_input_init(10.0f, 450u) == 0);

    /* 0) Before any pointer input the cursor reports the screen centre, not
     *    (0,0) on the edge-scroll zone; key messages carry the same point. */
    {
        int32_t cx = -1, cy = -1;
        ra2_input_get_cursor_pos(&cx, &cy);
        assert(cx == 400 && cy == 300);
        ra2_win32_msg_t k;
        ra2_input_key_event(RA2_VK_SHIFT, true, 0);
        ra2_input_key_event(RA2_VK_SHIFT, false, 0);
        assert(ra2_input_pop_message(&k) && k.msg == RA2_WM_KEYDOWN && k.pt_x == 400 && k.pt_y == 300);
        assert(ra2_input_pop_message(&k) && k.msg == RA2_WM_KEYUP);
        assert(ra2_input_queue_count() == 0);
    }

    /* 1) Single-finger tap -> WM_MOUSEMOVE, WM_LBUTTONDOWN, WM_LBUTTONUP */
    ra2_touch_event_t t1 = { 1, RA2_TOUCH_BEGAN, 100.0f, 200.0f, 10 };
    ra2_touch_event_t t2 = { 1, RA2_TOUCH_ENDED, 102.0f, 201.0f, 60 };
    ra2_input_touch_event(&t1);
    ra2_input_touch_event(&t2);

    ra2_win32_msg_t m;
    /* PeekMessageA with PM_NOREMOVE does not remove */
    assert(ra2_input_peek_message(&m, 0, 0, RA2_PM_NOREMOVE));
    assert(m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 102 && m.pt_y == 201);
    assert(ra2_input_queue_count() == 3);

    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);
    assert(ra2_input_queue_count() == 0);

    /* 2) Single-finger drag past deadzone -> box selection (LMB down at start, moves, LMB up at end) */
    ra2_input_touch_event(&(ra2_touch_event_t){ 2, RA2_TOUCH_BEGAN, 50.0f,  50.0f,  100 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 2, RA2_TOUCH_MOVED, 120.0f, 150.0f, 120 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 2, RA2_TOUCH_ENDED, 200.0f, 250.0f, 160 });

    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE   && m.pt_x == 50  && m.pt_y == 50);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN && m.pt_x == 50  && m.pt_y == 50);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE   && m.pt_x == 120 && m.pt_y == 150);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE   && m.pt_x == 200 && m.pt_y == 250);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP   && m.pt_x == 200 && m.pt_y == 250);
    assert(ra2_input_queue_count() == 0);

    /* 3) Two-finger tap -> RMB down/up at centroid */
    ra2_input_touch_event(&(ra2_touch_event_t){ 10, RA2_TOUCH_BEGAN, 300.0f, 300.0f, 200 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 11, RA2_TOUCH_BEGAN, 340.0f, 300.0f, 205 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 10, RA2_TOUCH_ENDED, 300.0f, 300.0f, 240 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 11, RA2_TOUCH_ENDED, 340.0f, 300.0f, 245 });

    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE   && m.pt_x == 320 && m.pt_y == 300);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONDOWN && m.pt_x == 320 && m.pt_y == 300);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONUP   && m.pt_x == 320 && m.pt_y == 300);
    assert(ra2_input_queue_count() == 0);

    /* 3b) Two-finger hold-drag -> RMB down at start centroid, MOUSEMOVE (MK_RBUTTON) follows, RMB up on lift */
    ra2_input_touch_event(&(ra2_touch_event_t){ 12, RA2_TOUCH_BEGAN, 300.0f, 300.0f, 250 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 13, RA2_TOUCH_BEGAN, 340.0f, 300.0f, 252 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 12, RA2_TOUCH_MOVED, 360.0f, 300.0f, 260 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 13, RA2_TOUCH_MOVED, 400.0f, 300.0f, 262 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 12, RA2_TOUCH_ENDED, 360.0f, 300.0f, 270 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 13, RA2_TOUCH_ENDED, 400.0f, 300.0f, 272 });
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE   && m.pt_x == 320 && m.pt_y == 300);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONDOWN && m.pt_x == 320 && m.pt_y == 300);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE   && m.pt_x == 350 && (m.wparam & RA2_MK_RBUTTON));
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE   && m.pt_x == 380 && (m.wparam & RA2_MK_RBUTTON));
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONUP   && m.pt_x == 380 && m.pt_y == 300);
    assert(ra2_input_queue_count() == 0);

    /* 4) Force-Attack mode (non-sticky) -> VK_CONTROL down + LMB down/up + VK_CONTROL up, reverts to NORMAL */
    ra2_input_set_mode(RA2_INPUT_MODE_FORCE_ATTACK, false);
    ra2_input_touch_event(&(ra2_touch_event_t){ 20, RA2_TOUCH_BEGAN, 400.0f, 250.0f, 300 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 20, RA2_TOUCH_ENDED, 400.0f, 250.0f, 320 });
    assert(ra2_input_get_mode() == RA2_INPUT_MODE_NORMAL);

    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN     && m.wparam == RA2_VK_CONTROL);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN && (m.wparam & RA2_MK_CONTROL));
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP       && m.wparam == RA2_VK_CONTROL);
    assert(ra2_input_queue_count() == 0);

    /* 5) External keyboard + GetAsyncKeyState semantics */
    ra2_input_key_event((uint8_t)'S', true, (uint32_t)'s');
    int16_t ks1 = ra2_input_get_async_key_state((uint8_t)'S');
    assert((ks1 & (int16_t)0x8000) != 0 && (ks1 & 0x0001) != 0);
    /* Second query clears bit 0 while key remains held */
    int16_t ks2 = ra2_input_get_async_key_state((uint8_t)'S');
    assert((ks2 & (int16_t)0x8000) != 0 && (ks2 & 0x0001) == 0);
    ra2_input_key_event((uint8_t)'S', false, 0);
    assert(ra2_input_get_async_key_state((uint8_t)'S') == 0);

    /* Filtered PeekMessageA: pull only WM_CHAR */
    assert(ra2_input_peek_message(&m, RA2_WM_CHAR, RA2_WM_CHAR, RA2_PM_REMOVE));
    assert(m.msg == RA2_WM_CHAR && m.wparam == (uint32_t)'s');

    ra2_input_shutdown();
    ra2_video_shutdown();
}

static void present_uniform_bgra(uint32_t value) {
    ra2_surface_lock_t lock;
    assert(ra2_video_lock(&lock) == 0);
    assert(lock.format == RA2_PIXFMT_BGRA8888);
    for (uint32_t y = 0; y < lock.height; ++y) {
        uint8_t *row = (uint8_t *)lock.pixels + (size_t)y * lock.pitch;
        for (uint32_t x = 0; x < lock.width; ++x) {
            memcpy(row + (size_t)x * 4u, &value, sizeof(value));
        }
    }
    ra2_video_unlock(NULL);
    assert(ra2_video_present() == 0);
}

static uint32_t frame_pixel(const ra2_frame_view_t *f, uint32_t x, uint32_t y) {
    uint32_t value;
    memcpy(&value, f->bgra_pixels + (size_t)y * f->pitch + (size_t)x * 4u, sizeof(value));
    return value;
}

static void check_uniform_frame(const ra2_frame_view_t *f, uint32_t value) {
    assert(f->bgra_pixels != NULL);
    for (uint32_t y = 0; y < f->height; ++y) {
        for (uint32_t x = 0; x < f->width; ++x) {
            assert(frame_pixel(f, x, y) == value);
        }
    }
}

static void present_single_pixel(uint32_t x, uint32_t value) {
    ra2_surface_lock_t lock;
    assert(ra2_video_lock(&lock) == 0);
    memcpy((uint8_t *)lock.pixels + (size_t)x * 4u, &value, sizeof(value));
    ra2_rect_t dirty = { (int32_t)x, 0, 1, 1 };
    ra2_video_unlock(&dirty);
    assert(ra2_video_present() == 0);
}

#define VIDEO_STRESS_FRAMES 600u

static atomic_bool g_video_producer_done;

static void *video_producer_thread(void *arg) {
    (void)arg;
    for (uint32_t i = 1; i <= VIDEO_STRESS_FRAMES; ++i) {
        if (i % 20u == 0u) {
            if ((i / 20u) % 2u == 1u) {
                assert(ra2_video_set_mode(8, 3, RA2_PIXFMT_BGRA8888) == 0);
            } else {
                assert(ra2_video_set_mode(4, 4, RA2_PIXFMT_BGRA8888) == 0);
            }
        }
        present_uniform_bgra(i);
        if (i % 8u == 0u) sched_yield();
    }
    atomic_store(&g_video_producer_done, true);
    return NULL;
}

static void test_video_held_frames_and_concurrency(void) {
    present_capture_t cap;
    memset(&cap, 0, sizeof(cap));
    assert(ra2_video_init(4, 4, RA2_PIXFMT_BGRA8888) == 0);
    ra2_video_set_present_callback(on_present, &cap);

    ra2_frame_view_t held, view;
    present_uniform_bgra(10);
    assert(ra2_video_acquire_frame(&held));
    assert(held.frame_seq == 1);

    /* Presenting while a frame is held keeps that frame stable. */
    present_uniform_bgra(20);
    present_uniform_bgra(30);
    assert(held.frame_seq == 1);
    check_uniform_frame(&held, 10);
    assert(cap.call_count == 3 && cap.last_seq == 3 && cap.sample_px[0] == 30);

    /* The latest frame becomes available on release without another present. */
    ra2_video_release_frame();
    assert(ra2_video_acquire_frame(&view));
    assert(view.frame_seq == 3);
    check_uniform_frame(&view, 30);

    /* Coalesced partial updates must reach both buffers. */
    present_single_pixel(0, 101);
    present_single_pixel(1, 102);
    present_single_pixel(2, 103);
    check_uniform_frame(&view, 30);
    ra2_video_release_frame();
    for (int pass = 0; pass < 3; ++pass) {
        if (pass > 0) present_single_pixel(3, 104);
        assert(ra2_video_acquire_frame(&view));
        assert(frame_pixel(&view, 0, 0) == 101);
        assert(frame_pixel(&view, 1, 0) == 102);
        assert(frame_pixel(&view, 2, 0) == 103);
        assert(frame_pixel(&view, 3, 0) == (pass > 0 ? 104u : 30u));
        assert(frame_pixel(&view, 0, 1) == 30);
        ra2_video_release_frame();
    }

    /* Mode changes succeed immediately and retain the reader's old buffer. */
    present_uniform_bgra(40);
    assert(ra2_video_acquire_frame(&held));
    uint64_t held_seq = held.frame_seq;
    present_uniform_bgra(50);
    assert(ra2_video_set_mode(8, 3, RA2_PIXFMT_BGRA8888) == 0);
    check_uniform_frame(&held, 40);
    present_uniform_bgra(60);
    assert(ra2_video_set_mode(4, 4, RA2_PIXFMT_BGRA8888) == 0);
    present_uniform_bgra(70);
    assert(held.width == 4 && held.height == 4 && held.frame_seq == held_seq);
    check_uniform_frame(&held, 40);
    ra2_video_release_frame();
    assert(ra2_video_acquire_frame(&view));
    assert(view.width == 4 && view.height == 4);
    check_uniform_frame(&view, 70);
    ra2_video_release_frame();

    ra2_video_set_present_callback(NULL, NULL);
    atomic_store(&g_video_producer_done, false);
    pthread_t producer;
    assert(pthread_create(&producer, NULL, video_producer_thread, NULL) == 0);

    uint64_t last_seq = 0;
    uint32_t last_value = 0;
    for (;;) {
        bool done = atomic_load(&g_video_producer_done);
        assert(ra2_video_acquire_frame(&view));
        assert((view.width == 4 && view.height == 4) || (view.width == 8 && view.height == 3));
        assert(view.pitch == view.width * 4u);
        uint32_t value = frame_pixel(&view, 0, 0);
        check_uniform_frame(&view, value);
        assert(view.frame_seq >= last_seq);
        last_seq = view.frame_seq;
        if (value != 0 && view.frame_seq > held_seq + 3u) {
            assert(value >= last_value);
            assert(view.frame_seq == held_seq + 3u + value);
            last_value = value;
        }
        sched_yield();
        check_uniform_frame(&view, value);
        ra2_video_release_frame();
        if (done) break;
    }
    assert(pthread_join(producer, NULL) == 0);
    assert(ra2_video_acquire_frame(&view));
    check_uniform_frame(&view, VIDEO_STRESS_FRAMES);
    assert(view.frame_seq == held_seq + 3u + VIDEO_STRESS_FRAMES);

    /* Shutdown also defers freeing a frame that is still held. */
    ra2_video_shutdown();
    check_uniform_frame(&view, VIDEO_STRESS_FRAMES);
    ra2_video_release_frame();
    assert(!ra2_video_acquire_frame(&view));
}

static void test_monotonic_clock(void) {
    ra2_hal_config_t cfg;
    ra2_hal_default_config(&cfg);
    assert(ra2_hal_init(&cfg) == 0);
    assert(ra2_hal_perf_freq() == 1000000000ull);
    uint64_t t0 = ra2_hal_time_ns();
    ra2_hal_sleep_ms(5);
    uint64_t t1 = ra2_hal_time_ns();
    assert(t1 > t0);
    ra2_hal_shutdown();
}

/* Reference: the original scalar ra2_video_convert_rect (pre-SIMD), byte-for-byte. */
static void ref_convert_rect(const uint8_t *src, uint32_t src_pitch, ra2_pixel_format_t fmt,
                             const uint32_t *pal, uint8_t *dst, uint32_t dst_pitch, ra2_rect_t rc) {
    for (int32_t row = 0; row < rc.h; ++row) {
        int32_t y = rc.y + row;
        uint8_t *dr = dst + (size_t)y * dst_pitch + (size_t)rc.x * 4u;
        for (int32_t x = 0; x < rc.w; ++x) {
            uint8_t *d = dr + (size_t)x * 4u;
            if (fmt == RA2_PIXFMT_BGRA8888) {
                memcpy(d, src + (size_t)y * src_pitch + (size_t)(rc.x + x) * 4u, 4);
            } else if (fmt == RA2_PIXFMT_INDEX8) {
                uint32_t c = pal[src[(size_t)y * src_pitch + (size_t)(rc.x + x)]];
                d[0] = (uint8_t)c; d[1] = (uint8_t)(c >> 8); d[2] = (uint8_t)(c >> 16); d[3] = (uint8_t)(c >> 24);
            } else {
                uint16_t px;
                memcpy(&px, src + (size_t)y * src_pitch + (size_t)(rc.x + x) * 2u, 2);
                uint8_t r5, g, b5 = (uint8_t)(px & 0x1Fu);
                if (fmt == RA2_PIXFMT_RGB565) {
                    r5 = (uint8_t)((px >> 11) & 0x1Fu); g = (uint8_t)((px >> 5) & 0x3Fu);
                    d[1] = (uint8_t)((g << 2) | (g >> 4));
                } else {
                    r5 = (uint8_t)((px >> 10) & 0x1Fu); g = (uint8_t)((px >> 5) & 0x1Fu);
                    d[1] = (uint8_t)((g << 3) | (g >> 2));
                }
                d[0] = (uint8_t)((b5 << 3) | (b5 >> 2));
                d[2] = (uint8_t)((r5 << 3) | (r5 >> 2));
                d[3] = 0xFFu;
            }
        }
    }
}

static uint32_t xorshift32(uint32_t *st) {
    uint32_t x = *st; x ^= x << 13; x ^= x >> 17; x ^= x << 5; return *st = x;
}

static void test_video_convert_simd_matches_scalar(void) {
    /* 1) Exhaustive: every 16-bit value for both 16-bit formats, one 65536x1 row. */
    {
        uint16_t *src = malloc(65536u * 2u);
        uint8_t *a = malloc(65536u * 4u), *b = malloc(65536u * 4u);
        assert(src && a && b);
        for (uint32_t i = 0; i < 65536u; ++i) src[i] = (uint16_t)i;
        ra2_pixel_format_t fmts[2] = { RA2_PIXFMT_RGB565, RA2_PIXFMT_XRGB1555 };
        for (int f = 0; f < 2; ++f) {
            memset(a, 0xA5, 65536u * 4u); memset(b, 0xA5, 65536u * 4u);
            ra2_rect_t rc = { 0, 0, 65536, 1 };
            ra2_video_convert_rect((const uint8_t *)src, 65536u * 2u, fmts[f], NULL, a, 65536u * 4u, rc);
            ref_convert_rect((const uint8_t *)src, 65536u * 2u, fmts[f], NULL, b, 65536u * 4u, rc);
            assert(memcmp(a, b, 65536u * 4u) == 0);
        }
        free(src); free(a); free(b);
    }
    /* 2) Random surfaces and sub-rects: odd x offsets, widths 1..40 and full rows, odd pitches,
     *    untouched pixels outside the rect must keep their canary value. */
    {
        enum { W = 1031, H = 37 };
        const uint32_t sp16 = W * 2u + 6u, sp8 = W + 3u, sp32 = W * 4u + 12u, dp = W * 4u + 20u;
        uint8_t *src = malloc((size_t)sp32 * H);
        uint8_t *a = malloc((size_t)dp * H), *b = malloc((size_t)dp * H);
        uint32_t pal[256];
        assert(src && a && b);
        uint32_t st = 0x12345678u;
        for (size_t i = 0; i < (size_t)sp32 * H; ++i) src[i] = (uint8_t)xorshift32(&st);
        for (int i = 0; i < 256; ++i) pal[i] = xorshift32(&st);
        ra2_pixel_format_t fmts[4] = { RA2_PIXFMT_RGB565, RA2_PIXFMT_XRGB1555, RA2_PIXFMT_INDEX8, RA2_PIXFMT_BGRA8888 };
        uint32_t sps[4] = { sp16, sp16, sp8, sp32 };
        for (int f = 0; f < 4; ++f) {
            for (int iter = 0; iter < 400; ++iter) {
                ra2_rect_t rc;
                if (iter == 0) { rc = (ra2_rect_t){ 0, 0, W, H }; }
                else {
                    int32_t w = (iter % 3 == 0) ? (int32_t)(xorshift32(&st) % W) + 1 : (int32_t)(xorshift32(&st) % 40u) + 1;
                    int32_t x = (int32_t)(xorshift32(&st) % (uint32_t)(W - w + 1));
                    int32_t h = (int32_t)(xorshift32(&st) % H) + 1;
                    int32_t y = (int32_t)(xorshift32(&st) % (uint32_t)(H - h + 1));
                    rc = (ra2_rect_t){ x, y, w, h };
                }
                memset(a, 0x5A, (size_t)dp * H); memset(b, 0x5A, (size_t)dp * H);
                ra2_video_convert_rect(src, sps[f], fmts[f], pal, a, dp, rc);
                ref_convert_rect(src, sps[f], fmts[f], pal, b, dp, rc);
                assert(memcmp(a, b, (size_t)dp * H) == 0);
            }
        }
        free(src); free(a); free(b);
    }
    /* 3) Informational micro-benchmark: full 1024x768 RGB565 frame. */
    {
        enum { W = 1024, H = 768, N = 200 };
        uint8_t *src = malloc((size_t)W * H * 2u), *dst = malloc((size_t)W * H * 4u);
        assert(src && dst);
        uint32_t st = 0xC0FFEEu;
        for (size_t i = 0; i < (size_t)W * H * 2u; ++i) src[i] = (uint8_t)xorshift32(&st);
        ra2_rect_t rc = { 0, 0, W, H };
        struct timespec t0, t1;
        clock_gettime(CLOCK_MONOTONIC, &t0);
        for (int i = 0; i < N; ++i) ra2_video_convert_rect(src, W * 2u, RA2_PIXFMT_RGB565, NULL, dst, W * 4u, rc);
        clock_gettime(CLOCK_MONOTONIC, &t1);
        double us_simd = ((double)(t1.tv_sec - t0.tv_sec) * 1e6 + (double)(t1.tv_nsec - t0.tv_nsec) / 1e3) / N;
        clock_gettime(CLOCK_MONOTONIC, &t0);
        for (int i = 0; i < N; ++i) ref_convert_rect(src, W * 2u, RA2_PIXFMT_RGB565, NULL, dst, W * 4u, rc);
        clock_gettime(CLOCK_MONOTONIC, &t1);
        double us_ref = ((double)(t1.tv_sec - t0.tv_sec) * 1e6 + (double)(t1.tv_nsec - t0.tv_nsec) / 1e3) / N;
        printf("       convert_rect 1024x768 RGB565: %.1f us/frame (reference scalar %.1f us)\n", us_simd, us_ref);
        free(src); free(dst);
    }
}


static void drain_input_queue(void) {
    ra2_win32_msg_t m;
    while (ra2_input_pop_message(&m)) {
    }
}

/* Pointer lock: the HAL cursor is the only pointer state. Absolute UIKit
 * positions must not move it while locked, relative deltas continue from
 * SetCursorPos, and unlocking restores the absolute paths. */
static void test_input_pointer_lock_single_source(void) {
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 800.0f, 600.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    assert(ra2_input_init(10.0f, 450u) == 0);
    assert(!ra2_input_get_pointer_locked());

    int32_t cx = -1, cy = -1;
    ra2_win32_msg_t m;

    /* Unlocked: absolute moves still work, relative moves are ignored. */
    ra2_input_mouse_move(100.0f, 100.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 100 && cy == 100);
    ra2_input_mouse_move_relative(50.0f, 50.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 100 && cy == 100);
    drain_input_queue();

    ra2_input_set_pointer_locked(true);
    assert(ra2_input_get_pointer_locked());

    /* Relative deltas accumulate from the current cursor (+y is down). */
    ra2_input_mouse_move_relative(20.0f, -10.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 120 && cy == 90);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 120 && m.pt_y == 90);

    /* Fractional deltas are not lost. */
    for (int i = 0; i < 4; ++i) ra2_input_mouse_move_relative(0.5f, 0.25f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 122 && cy == 91);
    drain_input_queue();

    /* Competing absolute sources while locked (the old flicker): an
     * indirect-pointer move, a button release and a wheel event carrying a
     * stale UIKit position at the right/bottom edge must leave the cursor. */
    ra2_input_mouse_move(799.0f, 120.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 122 && cy == 91);
    assert(ra2_input_queue_count() == 0);

    ra2_input_mouse_button(0, true, 760.0f, 599.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 122 && cy == 91);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN && m.pt_x == 122 && m.pt_y == 91);
    ra2_input_mouse_button(0, false, 799.0f, 599.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 122 && cy == 91);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP && m.pt_x == 122 && m.pt_y == 91);

    ra2_input_mouse_wheel(120, 799.0f, 599.0f);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEWHEEL && m.pt_x == 122 && m.pt_y == 91);
    drain_input_queue();

    /* Button at cursor never changes the position. */
    ra2_input_mouse_button_at_cursor(1, true);
    ra2_input_mouse_button_at_cursor(1, false);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 122 && cy == 91);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONDOWN && m.pt_x == 122 && m.pt_y == 91);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONUP && m.pt_x == 122 && m.pt_y == 91);

    /* SetCursorPos moves the same cursor; the next delta continues from it. */
    ra2_input_set_cursor_pos(300, 200);
    ra2_input_mouse_move_relative(5.0f, 5.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 305 && cy == 205);
    drain_input_queue();

    /* Finger touch still moves the cursor while locked; deltas follow it. */
    ra2_touch_event_t tb = { 7, RA2_TOUCH_BEGAN, 400.0f, 300.0f, 10 };
    ra2_touch_event_t te = { 7, RA2_TOUCH_ENDED, 400.0f, 300.0f, 60 };
    ra2_input_touch_event(&tb);
    ra2_input_touch_event(&te);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 400 && cy == 300);
    ra2_input_mouse_move_relative(-3.0f, 2.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 397 && cy == 302);
    drain_input_queue();

    /* Clamped to the screen. */
    ra2_input_mouse_move_relative(5000.0f, 5000.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 799 && cy == 599);
    ra2_input_mouse_move_relative(-5000.0f, -5000.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 0 && cy == 0);
    ra2_input_mouse_move_relative(10.0f, 10.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 10 && cy == 10);
    drain_input_queue();

    /* Unlock: absolute positions apply again, relative deltas do not. */
    ra2_input_set_pointer_locked(false);
    ra2_input_mouse_move_relative(30.0f, 30.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 10 && cy == 10);
    ra2_input_mouse_move(640.0f, 480.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 640 && cy == 480);
    ra2_input_mouse_button(0, true, 650.0f, 470.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 650 && cy == 470);
    ra2_input_mouse_button(0, false, 650.0f, 470.0f);
    drain_input_queue();

    /* Letterboxed viewport with zoom: relative deltas are in screen points. */
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp2 = { 1000.0f, 600.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp2);
    assert(ra2_input_init(10.0f, 450u) == 0);
    ra2_input_set_pointer_locked(true);
    ra2_input_set_cursor_pos(400, 300);
    ra2_input_mouse_move_relative(0.0f, 0.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 400 && cy == 300);
    /* 1000x600 screen, 800x600 game -> scale 1, 100 pt bars left/right. */
    ra2_input_mouse_move_relative(40.0f, -20.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 440 && cy == 280);
    ra2_input_set_pointer_locked(false);

    ra2_input_shutdown();
    ra2_video_shutdown();
}

/* HUD modes (F-Atk, F-Move, Waypt, RMB) hold modifiers across clicks, apply to
 * both touch and mouse (locked and unlocked), and release cleanly on toggle-off
 * or app deactivation. Also verifies H/ESC/TAB/L/K key delivery and top-right
 * menu corner clicks. */
static void test_input_hud_modes_and_keys(void) {
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 800.0f, 600.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    assert(ra2_input_init(10.0f, 450u) == 0);

    ra2_win32_msg_t m;

    /* 1) Sticky Force-Attack holds VK_CONTROL across frames for touch and mouse. */
    ra2_input_set_mode(RA2_INPUT_MODE_FORCE_ATTACK, true);
    assert((ra2_input_get_async_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) != 0);
    assert((ra2_input_get_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) != 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.wparam == RA2_VK_CONTROL);
    assert(ra2_input_queue_count() == 0);

    /* Touch tap while sticky F-Atk stays active: Ctrl remains held after tap. */
    ra2_input_touch_event(&(ra2_touch_event_t){ 1, RA2_TOUCH_BEGAN, 200.0f, 150.0f, 10 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 1, RA2_TOUCH_ENDED, 200.0f, 150.0f, 40 });
    assert(ra2_input_get_mode() == RA2_INPUT_MODE_FORCE_ATTACK);
    assert((ra2_input_get_async_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) != 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN && (m.wparam & RA2_MK_CONTROL));
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP && (m.wparam & RA2_MK_CONTROL));
    assert(ra2_input_queue_count() == 0);

    /* Mouse click while sticky F-Atk stays active. */
    ra2_input_mouse_button(0, true, 210.0f, 160.0f);
    ra2_input_mouse_button(0, false, 210.0f, 160.0f);
    assert((ra2_input_get_async_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) != 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN && (m.wparam & RA2_MK_CONTROL));
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP && (m.wparam & RA2_MK_CONTROL));

    /* Switching directly to Force-Move releases VK_CONTROL and presses VK_MENU. */
    ra2_input_set_mode(RA2_INPUT_MODE_FORCE_MOVE, true);
    assert((ra2_input_get_async_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) == 0);
    assert((ra2_input_get_async_key_state(RA2_VK_MENU) & (int16_t)0x8000) != 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP && m.wparam == RA2_VK_CONTROL);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.wparam == RA2_VK_MENU);

    /* 2) Sticky Waypoint holds 'Z' across multiple clicks, releasing 'Z' on toggle-off. */
    ra2_input_set_mode(RA2_INPUT_MODE_WAYPOINT, true);
    assert((ra2_input_get_async_key_state(RA2_VK_MENU) & (int16_t)0x8000) == 0);
    assert((ra2_input_get_async_key_state((uint8_t)'Z') & (int16_t)0x8000) != 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP && m.wparam == RA2_VK_MENU);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.wparam == (uint32_t)'Z');

    for (int i = 0; i < 3; ++i) {
        float x = 100.0f + (float)i * 80.0f;
        ra2_input_touch_event(&(ra2_touch_event_t){ (uint64_t)(10 + i), RA2_TOUCH_BEGAN, x, 200.0f, (uint32_t)(100 + i * 50) });
        ra2_input_touch_event(&(ra2_touch_event_t){ (uint64_t)(10 + i), RA2_TOUCH_ENDED, x, 200.0f, (uint32_t)(120 + i * 50) });
        assert((ra2_input_get_async_key_state((uint8_t)'Z') & (int16_t)0x8000) != 0);
        assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
        assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
        assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);
    }
    ra2_input_set_mode(RA2_INPUT_MODE_NORMAL, false);
    assert((ra2_input_get_async_key_state((uint8_t)'Z') & (int16_t)0x8000) == 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP && m.wparam == (uint32_t)'Z');
    assert(ra2_input_queue_count() == 0);

    /* 3) RMB mode remaps touch tap, touch drag, unlocked mouse LMB, and locked mouse LMB. */
    ra2_input_set_mode(RA2_INPUT_MODE_RIGHT_CLICK, true);
    ra2_input_touch_event(&(ra2_touch_event_t){ 30, RA2_TOUCH_BEGAN, 300.0f, 300.0f, 300 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 30, RA2_TOUCH_ENDED, 300.0f, 300.0f, 320 });
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONUP);

    /* Touch drag in RMB mode holds right button (not left). */
    ra2_input_touch_event(&(ra2_touch_event_t){ 31, RA2_TOUCH_BEGAN, 300.0f, 300.0f, 350 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 31, RA2_TOUCH_MOVED, 360.0f, 300.0f, 370 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 31, RA2_TOUCH_ENDED, 380.0f, 300.0f, 390 });
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && (m.wparam & RA2_MK_RBUTTON));
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && (m.wparam & RA2_MK_RBUTTON));
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONUP);

    /* Unlocked mouse LMB -> RMB; turning mode off mid-click still releases RMB cleanly. */
    ra2_input_mouse_button(0, true, 410.0f, 220.0f);
    ra2_input_set_mode(RA2_INPUT_MODE_NORMAL, false);
    ra2_input_mouse_button(0, false, 410.0f, 220.0f);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONDOWN && m.pt_x == 410 && m.pt_y == 220);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONUP && m.pt_x == 410 && m.pt_y == 220);
    assert((ra2_input_get_async_key_state(RA2_VK_RBUTTON) & (int16_t)0x8000) == 0);

    /* Locked mouse LMB -> RMB (at cursor) + non-sticky auto-revert. */
    ra2_input_set_pointer_locked(true);
    ra2_input_set_cursor_pos(760, 20);
    ra2_input_set_mode(RA2_INPUT_MODE_RIGHT_CLICK, false);
    ra2_input_mouse_button_at_cursor(0, true);
    ra2_input_mouse_button_at_cursor(0, false);
    assert(ra2_input_get_mode() == RA2_INPUT_MODE_NORMAL);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONDOWN && m.pt_x == 760 && m.pt_y == 20);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONUP && m.pt_x == 760 && m.pt_y == 20);

    /* 4) Top-right menu corner click delivers both down and up (locked mouse and touch). */
    ra2_input_mouse_button_at_cursor(0, true);
    ra2_input_mouse_button_at_cursor(0, false);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN && m.pt_x == 760 && m.pt_y == 20);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP && m.pt_x == 760 && m.pt_y == 20);
    ra2_input_set_pointer_locked(false);
    ra2_input_touch_event(&(ra2_touch_event_t){ 40, RA2_TOUCH_BEGAN, 780.0f, 18.0f, 500 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 40, RA2_TOUCH_ENDED, 780.0f, 18.0f, 530 });
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 780 && m.pt_y == 18);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN && m.pt_x == 780 && m.pt_y == 18);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP && m.pt_x == 780 && m.pt_y == 18);

    /* 5) App deactivation releases held HUD mode modifier and resets mode. */
    ra2_input_set_mode(RA2_INPUT_MODE_WAYPOINT, true);
    drain_input_queue();
    ra2_input_set_app_active(false);
    assert(ra2_input_get_mode() == RA2_INPUT_MODE_NORMAL);
    assert((ra2_input_get_async_key_state((uint8_t)'Z') & (int16_t)0x8000) == 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP && m.wparam == (uint32_t)'Z');
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_ACTIVATEAPP && m.wparam == 0u);
    assert(ra2_input_queue_count() == 0);

    /* 6) Keyboard H, ESC, TAB, L (Sell), K (Repair) all deliver down/char/up cleanly. */
    static const struct { uint8_t vk; uint32_t ch; } keys[] = {
        { (uint8_t)'H',  (uint32_t)'h' },
        { RA2_VK_ESCAPE, 0x1Bu         },
        { RA2_VK_TAB,    (uint32_t)'\t' },
        { (uint8_t)'L',  (uint32_t)'l' },
        { (uint8_t)'K',  (uint32_t)'k' },
    };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); ++i) {
        ra2_input_key_event(keys[i].vk, true, keys[i].ch);
        assert((ra2_input_get_async_key_state(keys[i].vk) & (int16_t)0x8000) != 0);
        assert((ra2_input_get_key_state(keys[i].vk) & (int16_t)0x8000) != 0);
        ra2_input_key_event(keys[i].vk, false, 0u);
        assert((ra2_input_get_async_key_state(keys[i].vk) & (int16_t)0x8000) == 0);
        assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.wparam == keys[i].vk);
        assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_CHAR    && m.wparam == keys[i].ch);
        assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP   && m.wparam == keys[i].vk);
        assert(ra2_input_queue_count() == 0);
    }

    ra2_input_shutdown();
    ra2_video_shutdown();
}

/* Last input device: touch -> mouse (unlocked and locked) -> touch, events that
 * must not switch, default/re-init behaviour, and concurrent readers. */
static void touch_began(uint64_t id, float x, float y) {
    ra2_touch_event_t ev = { id, RA2_TOUCH_BEGAN, x, y, 0u };
    ra2_input_touch_event(&ev);
}
static void touch_end(uint64_t id, float x, float y) {
    ra2_touch_event_t ev = { id, RA2_TOUCH_ENDED, x, y, 10u };
    ra2_input_touch_event(&ev);
}

static atomic_int  g_conc_stop = 0;
static atomic_int  g_conc_bad = 0;

static void *device_reader_thread(void *arg) {
    (void)arg;
    uint32_t last_gen = ra2_input_get_device_generation();
    while (!atomic_load(&g_conc_stop)) {
        uint32_t g = ra2_input_get_device_generation();
        ra2_input_device_t d = ra2_input_get_last_device();
        if (g < last_gen || (d != RA2_INPUT_DEVICE_TOUCH && d != RA2_INPUT_DEVICE_MOUSE)) {
            atomic_store(&g_conc_bad, 1);
        }
        last_gen = g;
    }
    return NULL;
}

static void *device_writer_thread(void *arg) {
    uintptr_t id = (uintptr_t)arg;
    for (int i = 0; i < 20000; ++i) {
        if ((i + (int)id) % 2 == 0) {
            if (i % 4 == 0) ra2_input_mouse_move_relative(1.0f, 0.0f);
            else ra2_input_mouse_button_at_cursor(0u, true);
            ra2_input_mouse_button_at_cursor(0u, false);
        } else {
            touch_began(100u + id, 50.0f, 50.0f);
            touch_end(100u + id, 50.0f, 50.0f);
        }
    }
    return NULL;
}

static void test_input_last_device(void) {
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 800.0f, 600.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);

    /* HAL default (no host call) is MOUSE. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_init(10.0f, 450u) == 0);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);

    /* iPad host: default TOUCH, before or after init. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_init(10.0f, 450u) == 0);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == 0u);
    uint32_t gen = 0u;

    /* Unlocked: absolute mouse move -> MOUSE. */
    assert(!ra2_input_get_pointer_locked());
    ra2_input_mouse_move(100.0f, 100.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_get_device_generation() == ++gen);
    /* Same position again: zero motion, no change, no generation bump. */
    ra2_input_mouse_move(100.0f, 100.0f);
    assert(ra2_input_get_device_generation() == gen);
    ra2_input_mouse_move(140.0f, 120.0f);
    assert(ra2_input_get_device_generation() == gen);

    /* Events that must not switch. */
    ra2_input_set_pointer_locked(true);
    ra2_input_set_pointer_locked(false);
    ra2_input_set_cursor_pos(10, 10);
    ra2_input_key_event('A', true, 'a');
    ra2_input_key_event('A', false, 0u);
    ra2_input_mouse_move_relative(5.0f, 5.0f); /* ignored while unlocked */
    ra2_input_set_app_active(false);
    ra2_input_set_app_active(true);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_get_device_generation() == gen);

    /* Finger press -> TOUCH immediately; finger lift does not change it. */
    touch_began(1u, 200.0f, 200.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == ++gen);
    touch_end(1u, 200.0f, 200.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    drain_input_queue();

    /* Mouse click (unlocked) -> MOUSE; its release keeps MOUSE. */
    ra2_input_mouse_button(0u, true, 300.0f, 300.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_get_device_generation() == ++gen);
    ra2_input_mouse_button(0u, false, 300.0f, 300.0f);
    assert(ra2_input_get_device_generation() == gen);

    /* Finger press -> TOUCH. */
    touch_began(2u, 210.0f, 210.0f);
    touch_end(2u, 210.0f, 210.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == ++gen);

    /* Same absolute position as before the finger press still counts as mouse. */
    ra2_input_mouse_move(140.0f, 120.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_get_device_generation() == ++gen);

    /* Locked: absolute UIKit positions are ignored and do not switch. */
    touch_began(3u, 220.0f, 220.0f);
    touch_end(3u, 220.0f, 220.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == ++gen);
    ra2_input_set_pointer_locked(true);
    ra2_input_mouse_move(500.0f, 400.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == gen);

    /* Locked: zero relative delta does not switch; non-zero does. */
    ra2_input_mouse_move_relative(0.0f, 0.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    ra2_input_mouse_move_relative(3.0f, -2.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_get_device_generation() == ++gen);

    /* Locked: finger press -> TOUCH; click at cursor -> MOUSE. */
    touch_began(4u, 230.0f, 230.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == ++gen);
    touch_end(4u, 230.0f, 230.0f);
    ra2_input_mouse_button_at_cursor(1u, true);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_get_device_generation() == ++gen);
    ra2_input_mouse_button_at_cursor(1u, false);
    assert(ra2_input_get_device_generation() == gen);

    /* Locked: finger press -> TOUCH; wheel -> MOUSE; zero wheel does not. */
    touch_began(5u, 240.0f, 240.0f);
    touch_end(5u, 240.0f, 240.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == ++gen);
    ra2_input_mouse_wheel(0, 0.0f, 0.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    ra2_input_mouse_wheel(120, 0.0f, 0.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_get_device_generation() == ++gen);

    /* Button release while in touch mode (e.g. synthesized on unlock) keeps TOUCH. */
    touch_began(6u, 250.0f, 250.0f);
    touch_end(6u, 250.0f, 250.0f);
    assert(ra2_input_get_device_generation() == ++gen);
    ra2_input_mouse_button_at_cursor(0u, false);
    ra2_input_set_pointer_locked(false);
    ra2_input_mouse_button(0u, false, 10.0f, 10.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == gen);

    /* Touch move/end without a new press does not switch. */
    ra2_input_mouse_move(160.0f, 160.0f);
    assert(ra2_input_get_device_generation() == ++gen);
    {
        ra2_touch_event_t mv = { 77u, RA2_TOUCH_MOVED, 1.0f, 1.0f, 0u };
        ra2_input_touch_event(&mv);
    }
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);

    /* Invalid default ignored. */
    ra2_input_set_default_device((ra2_input_device_t)7);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);

    /* Re-init restores the default (TOUCH) and resets the generation. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_init(10.0f, 450u) == 0);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == 0u);

    /* Concurrent writers and lock-free readers. */
    ra2_input_set_pointer_locked(true);
    {
        pthread_t rd[3], wr[3];
        atomic_store(&g_conc_stop, 0);
        atomic_store(&g_conc_bad, 0);
        for (int i = 0; i < 3; ++i) assert(pthread_create(&rd[i], NULL, device_reader_thread, NULL) == 0);
        for (int i = 0; i < 3; ++i) assert(pthread_create(&wr[i], NULL, device_writer_thread, (void *)(uintptr_t)i) == 0);
        for (int i = 0; i < 3; ++i) pthread_join(wr[i], NULL);
        atomic_store(&g_conc_stop, 1);
        for (int i = 0; i < 3; ++i) pthread_join(rd[i], NULL);
        assert(!atomic_load(&g_conc_bad));
        ra2_input_device_t d = ra2_input_get_last_device();
        assert(d == RA2_INPUT_DEVICE_TOUCH || d == RA2_INPUT_DEVICE_MOUSE);
    }
    ra2_input_set_pointer_locked(false);

    /* Leave global default as the HAL default for any later test. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    ra2_input_shutdown();
    ra2_video_shutdown();
}

/* Menu coordinate chain and host fallback cursor overlay. */
static ra2_cursor_display_state_t g_fake_cursor;
static bool g_fake_cursor_available = true;

static bool fake_cursor_provider(ra2_cursor_display_state_t *out) {
    if (!g_fake_cursor_available) return false;
    *out = g_fake_cursor;
    return true;
}

static void test_menu_coordinates_and_host_cursor(void) {
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    /* iPad Pro 11" landscape 1194x834: 800x600 fit -> scale 1.39, fit 1112x834, bars x in [0,41). */
    ra2_viewport_t vp = { 1194.0f, 834.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    assert(ra2_input_init(10.0f, 450u) == 0);

    /* Round trip: every sampled game pixel -> screen -> game returns itself,
     * with letterbox, and with zoom 2x + pan. */
    for (int pass = 0; pass < 2; ++pass) {
        if (pass == 1) ra2_video_adjust_zoom_pan(2.0f, 0.1f, -0.1f);
        for (int32_t gy = 0; gy < 600; gy += 37) {
            for (int32_t gx = 0; gx < 800; gx += 41) {
                float sx = 0, sy = 0;
                ra2_video_game_to_screen(gx, gy, &sx, &sy);
                int32_t rx = -1, ry = -1;
                ra2_video_screen_to_game(sx, sy, &rx, &ry);
                assert(rx == gx && ry == gy);
            }
        }
    }
    ra2_video_reset_viewport();
    vp.zoom = 1.0f; vp.pan_x = 0.0f; vp.pan_y = 0.0f;
    ra2_video_set_viewport(&vp);

    /* Known points: game (0,0) centre is half a pixel inside the fit rect. */
    float sx = 0, sy = 0;
    ra2_video_game_to_screen(0, 0, &sx, &sy);
    assert(fabsf(sx - (41.0f + 0.5f * 1.39f)) < 0.01f);
    assert(fabsf(sy - 0.5f * 1.39f) < 0.01f);
    ra2_video_game_to_screen(400, 300, &sx, &sy);
    int32_t gx = -1, gy = -1;
    ra2_video_screen_to_game(sx, sy, &gx, &gy);
    assert(gx == 400 && gy == 300);
    assert(fabsf(sx - 597.0f) < 0.8f && fabsf(sy - 417.0f) < 0.8f);

    /* Unlocked absolute mouse: view point -> game coordinate in the message. */
    ra2_win32_msg_t m;
    ra2_input_mouse_move(41.0f + 139.0f, 139.0f); /* 100 px, 100 px into the fit area */
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
    assert(m.pt_x == 100 && m.pt_y == 100);
    ra2_input_mouse_button(0, true, 597.0f, 417.0f);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN && m.pt_x == 400 && m.pt_y == 300);
    ra2_input_mouse_button(0, false, 597.0f, 417.0f);
    drain_input_queue();

    /* Locked relative motion with letterbox: deltas are view points, scaled by 1/1.39. */
    ra2_input_set_pointer_locked(true);
    ra2_input_set_cursor_pos(400, 300);
    ra2_input_mouse_move_relative(13.9f, -13.9f);
    int32_t cx = 0, cy = 0;
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 410 && cy == 290);
    /* Push far past the left/top: clamps to game (0,0) and stays there. */
    ra2_input_mouse_move_relative(-5000.0f, -5000.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 0 && cy == 0);
    /* After clamping, a small move back in responds immediately (re-anchored
     * on the edge pixel, not stuck out in the letterbox bar). */
    ra2_input_mouse_move_relative(13.9f, 13.9f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 10 && cy == 10);
    /* Push past right/bottom: clamps to (799, 599); small move back responds. */
    ra2_input_mouse_move_relative(9000.0f, 9000.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 799 && cy == 599);
    ra2_input_mouse_move_relative(-13.9f, -13.9f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 789 && cy == 589);
    drain_input_queue();

    /* Host cursor overlay. */
    ra2_host_cursor_overlay_t o;
    ra2_input_get_host_cursor_overlay(&o);
    assert(!o.visible); /* no provider: hidden */

    ra2_input_set_cursor_state_provider(fake_cursor_provider);
    g_fake_cursor_available = true;
    g_fake_cursor.idc = RA2_IDC_ARROW;
    g_fake_cursor.show_count = 0;
    g_fake_cursor.win32_visible = true;
    ra2_input_get_cursor_pos(&g_fake_cursor.game_x, &g_fake_cursor.game_y);

    /* Touch mode (iPad default): never draw. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_init(10.0f, 450u) == 0);
    ra2_input_set_pointer_locked(true);
    ra2_input_get_host_cursor_overlay(&o);
    assert(!o.visible);

    /* Mouse mode + should_show: draw at the mapped position. */
    ra2_input_mouse_move_relative(5.0f, 5.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    ra2_input_get_cursor_pos(&g_fake_cursor.game_x, &g_fake_cursor.game_y);
    ra2_input_get_host_cursor_overlay(&o);
    assert(o.visible);
    assert(o.idc == RA2_IDC_ARROW);
    float ex = 0, ey = 0;
    ra2_video_game_to_screen(g_fake_cursor.game_x, g_fake_cursor.game_y, &ex, &ey);
    assert(fabsf(o.screen_x - ex) < 1e-3f && fabsf(o.screen_y - ey) < 1e-3f);
    assert(o.screen_x > 41.0f && o.screen_x < 1153.0f);

    /* Game hides the system cursor (draws its own): no host cursor. */
    g_fake_cursor.show_count = -1;
    g_fake_cursor.win32_visible = false;
    ra2_input_get_host_cursor_overlay(&o);
    assert(!o.visible);
    g_fake_cursor.show_count = 0;
    g_fake_cursor.win32_visible = true;
    g_fake_cursor.idc = RA2_IDC_WAIT;
    ra2_input_get_host_cursor_overlay(&o);
    assert(o.visible && o.idc == RA2_IDC_WAIT);

    /* Finger press -> touch mode: hidden immediately. */
    ra2_touch_event_t tb = { 1u, RA2_TOUCH_BEGAN, 300.0f, 300.0f, 0u };
    ra2_input_touch_event(&tb);
    ra2_input_get_host_cursor_overlay(&o);
    assert(!o.visible);

    /* Provider reports unavailable: hidden even in mouse mode. */
    ra2_input_mouse_move_relative(2.0f, 0.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    g_fake_cursor_available = false;
    ra2_input_get_host_cursor_overlay(&o);
    assert(!o.visible);

    ra2_input_set_cursor_state_provider(NULL);
    ra2_input_set_pointer_locked(false);
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    ra2_input_shutdown();
    ra2_video_shutdown();
}

/* iPad fixes: HUD hit testing for the locked host cursor, finger-on-HUD note,
 * and releasing keyboard keys on deactivation. */
static void test_ipad_hud_and_key_release(void) {
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 800.0f, 600.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_init(10.0f, 450u) == 0);
    ra2_win32_msg_t m;

    /* Hit test: left/top inclusive, right/bottom exclusive, later rect wins, empty list. */
    ra2_input_set_hud_rects(NULL, 0);
    assert(ra2_input_hud_hit_test(10.0f, 10.0f) == -1);
    ra2_hud_rect_t rects[3] = {
        { 10.0f, 10.0f, 20.0f, 10.0f },
        { 10.0f, 30.0f, 20.0f, 10.0f },
        { 25.0f, 15.0f, 20.0f, 10.0f }, /* overlaps rect 0 */
    };
    ra2_input_set_hud_rects(rects, 3);
    assert(ra2_input_hud_hit_test(10.0f, 10.0f) == 0);
    assert(ra2_input_hud_hit_test(24.9f, 19.9f) == 0);
    assert(ra2_input_hud_hit_test(30.0f, 12.0f) == -1);
    assert(ra2_input_hud_hit_test(26.0f, 16.0f) == 2);
    assert(ra2_input_hud_hit_test(15.0f, 20.0f) == -1);
    assert(ra2_input_hud_hit_test(15.0f, 35.0f) == 1);
    assert(ra2_input_hud_hit_test(9.9f, 15.0f) == -1);

    /* Cursor screen position is the centre of the cursor pixel (1:1 viewport). */
    ra2_input_set_cursor_pos(100, 50);
    float sx = 0, sy = 0;
    ra2_input_get_cursor_screen_pos(&sx, &sy);
    assert(fabsf(sx - 100.5f) < 0.01f && fabsf(sy - 50.5f) < 0.01f);

    /* Locked left press on a HUD rect: swallowed, index returned, nothing queued. */
    ra2_hud_rect_t hud[2] = { { 90.0f, 40.0f, 30.0f, 20.0f }, { 90.0f, 70.0f, 30.0f, 20.0f } };
    ra2_input_set_hud_rects(hud, 2);
    ra2_input_set_pointer_locked(true);
    drain_input_queue();
    assert(ra2_input_hud_mouse_button(0, true) == 0);
    assert(ra2_input_queue_count() == 0);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_hud_mouse_button(0, false) == -1);
    assert(ra2_input_queue_count() == 0); /* paired release swallowed */

    /* Press outside HUD goes to the game, and so does its release. */
    ra2_input_set_cursor_pos(400, 300);
    assert(ra2_input_hud_mouse_button(0, true) == -1);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_hud_mouse_button(0, false) == -1);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);

    /* Right button on a HUD rect is not routed to the HUD. */
    ra2_input_set_cursor_pos(100, 50);
    assert(ra2_input_hud_mouse_button(1, true) == -1);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONDOWN);
    assert(ra2_input_hud_mouse_button(1, false) == -1);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_RBUTTONUP);

    /* Press outside, drag onto HUD, release: the release still reaches the game. */
    ra2_input_set_cursor_pos(400, 300);
    assert(ra2_input_hud_mouse_button(0, true) == -1);
    ra2_input_set_cursor_pos(100, 80);
    assert(ra2_input_hud_mouse_button(0, false) == -1);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);

    /* Press on HUD, move away, release: release is swallowed, no stray button-up. */
    ra2_input_set_cursor_pos(100, 50);
    assert(ra2_input_hud_mouse_button(0, true) == 0);
    ra2_input_set_cursor_pos(400, 300);
    assert(ra2_input_hud_mouse_button(0, false) == -1);
    assert(ra2_input_queue_count() == 0);

    /* Unlocked: no HUD routing. */
    ra2_input_set_pointer_locked(false);
    ra2_input_set_cursor_pos(100, 50);
    assert(ra2_input_hud_mouse_button(0, true) == -1);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_hud_mouse_button(0, false) == -1);
    drain_input_queue();

    /* Finger on a HUD button: device -> TOUCH, no message to the game. */
    ra2_input_mouse_move_relative(0.0f, 0.0f);
    ra2_input_set_pointer_locked(true);
    ra2_input_mouse_move_relative(4.0f, 0.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    drain_input_queue();
    uint32_t gen = ra2_input_get_device_generation();
    ra2_input_note_touch();
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_get_device_generation() == gen + 1u);
    assert(ra2_input_queue_count() == 0);
    ra2_input_note_touch(); /* already touch: no generation bump */
    assert(ra2_input_get_device_generation() == gen + 1u);

    /* Key release on deactivation. */
    ra2_input_key_event(RA2_VK_LEFT, true, 0u);
    ra2_input_key_event(RA2_VK_SHIFT, true, 0u);
    ra2_input_key_event('A', true, 'a');
    ra2_input_mouse_button_at_cursor(0, true);
    drain_input_queue();
    ra2_input_set_app_active(false);
    assert((ra2_input_get_key_state(RA2_VK_LEFT) & (int16_t)0x8000) == 0);
    assert((ra2_input_get_key_state(RA2_VK_SHIFT) & (int16_t)0x8000) == 0);
    assert((ra2_input_get_key_state('A') & (int16_t)0x8000) == 0);
    int ups = 0, btn_ups = 0;
    while (ra2_input_pop_message(&m)) {
        if (m.msg == RA2_WM_KEYUP) ups++;
        if (m.msg == RA2_WM_LBUTTONUP) btn_ups++;
    }
    assert(ups == 3);
    assert(btn_ups == 1); /* mouse button still released by the existing path */
    ra2_input_set_app_active(true);
    drain_input_queue();

    /* Explicit release keeps mouse buttons untouched. */
    ra2_input_key_event(RA2_VK_UP, true, 0u);
    ra2_input_key_event(RA2_VK_CONTROL, true, 0u);
    ra2_input_mouse_button_at_cursor(1, true);
    drain_input_queue();
    ra2_input_release_all_keys();
    assert((ra2_input_get_key_state(RA2_VK_UP) & (int16_t)0x8000) == 0);
    assert((ra2_input_get_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) == 0);
    assert((ra2_input_get_key_state(RA2_VK_RBUTTON) & (int16_t)0x8000) != 0);
    ups = 0;
    while (ra2_input_pop_message(&m)) {
        if (m.msg == RA2_WM_KEYUP) ups++;
        assert(m.msg != RA2_WM_RBUTTONUP);
    }
    assert(ups == 2);
    ra2_input_mouse_button_at_cursor(1, false);
    drain_input_queue();

    ra2_input_set_hud_rects(NULL, 0);
    ra2_input_set_pointer_locked(false);
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    ra2_input_shutdown();
    ra2_video_shutdown();
}

/* Mouse/keyboard messages queued without an event timestamp get MSG.time
 * from the monotonic clock; touch messages keep their own timestamp.
 * (Unverified whether MSG.time matters for hover tooltips.) */
static void test_input_message_time(void) {
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 800.0f, 600.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    assert(ra2_input_init(10.0f, 450u) == 0);
    ra2_win32_msg_t m;

    uint32_t t0 = ra2_hal_time_ms();
    ra2_input_mouse_move(100.0f, 100.0f);
    ra2_input_mouse_button(0, true, 100.0f, 100.0f);
    ra2_input_mouse_button(0, false, 100.0f, 100.0f);
    ra2_input_mouse_wheel(120, 100.0f, 100.0f);
    ra2_input_key_event(RA2_VK_SHIFT, true, 0);
    ra2_input_key_event(RA2_VK_SHIFT, false, 0);
    uint32_t t1 = ra2_hal_time_ms();
    int n = 0;
    while (ra2_input_pop_message(&m)) {
        assert(m.time_ms >= t0 && m.time_ms <= t1);
        n++;
    }
    assert(n >= 6);

    /* Touch keeps the supplied timestamp. */
    ra2_input_touch_event(&(ra2_touch_event_t){ 7, RA2_TOUCH_BEGAN, 100.0f, 200.0f, 10 });
    ra2_input_touch_event(&(ra2_touch_event_t){ 7, RA2_TOUCH_ENDED, 102.0f, 201.0f, 60 });
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.time_ms == 60);
    while (ra2_input_pop_message(&m)) { }

    ra2_input_shutdown();
    ra2_video_shutdown();
}

/* Arbitrary neutral test position; the HAL itself has no default target. */
#define TEST_PARK_X 700
#define TEST_PARK_Y 200

/* Touch park: after a touch gesture the cursor is moved to the chosen point by a queued
 * WM_MOUSEMOVE, GetCursorPos keeps the touch point until that move is consumed,
 * the next touch restores the cursor first, and mouse activity cancels it. */
static void park_setup(bool enabled) {
    ra2_input_set_touch_park(enabled, TEST_PARK_X, TEST_PARK_Y);
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 800.0f, 600.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH);
    assert(ra2_input_init(10.0f, 450u) == 0);
    drain_input_queue();
}

static void park_tap(uint64_t id, float x, float y) {
    touch_began(id, x, y);
    touch_end(id, x, y);
}

static void test_touch_park(void) {
    ra2_win32_msg_t m;
    int32_t cx = 0, cy = 0;

    /* Disabled by default: nothing queued after the tap. */
    ra2_input_set_touch_park(false, TEST_PARK_X, TEST_PARK_Y);
    assert(!ra2_input_get_touch_park(NULL, NULL));
    park_setup(false);
    park_tap(1u, 200.0f, 150.0f);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);
    assert(ra2_input_queue_count() == 0u);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 200 && cy == 150);

    /* Enabled: park move queued; cursor stays at the touch until consumed. */
    park_setup(true);
    assert(ra2_input_get_touch_park(NULL, NULL));
    park_tap(1u, 200.0f, 150.0f);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 200 && m.pt_y == 150);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);
    /* Peek does not consume. */
    assert(ra2_input_peek_message(&m, 0u, 0u, 0u) && m.msg == RA2_WM_MOUSEMOVE);
    assert(m.pt_x == TEST_PARK_X && m.pt_y == TEST_PARK_Y);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 200 && cy == 150);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == TEST_PARK_X && m.pt_y == TEST_PARK_Y);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == TEST_PARK_X && cy == TEST_PARK_Y);
    assert(ra2_input_queue_count() == 0u);

    /* Next touch: move back to the new touch point before anything else. */
    touch_began(2u, 300.0f, 250.0f);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 300 && m.pt_y == 250);
    assert(ra2_input_queue_count() == 0u);
    touch_end(2u, 300.0f, 250.0f);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 300 && m.pt_y == 250);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == TEST_PARK_X);
    assert(ra2_input_queue_count() == 0u);

    /* Next touch begins before the park move was consumed: park is dropped. */
    park_tap(3u, 100.0f, 100.0f);
    drain_input_queue(); /* consume the tap and its park move */
    park_tap(4u, 120.0f, 110.0f);
    /* Previous park was consumed by the drain: restore to the touch first. */
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 120 && m.pt_y == 110);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 120);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);
    assert(ra2_input_queue_count() == 1u); /* park pending */
    touch_began(5u, 500.0f, 400.0f);
    /* Park dropped, cursor never left (120,110); no restore needed. */
    assert(ra2_input_queue_count() == 0u);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 120 && cy == 110);
    touch_end(5u, 500.0f, 400.0f);
    drain_input_queue();

    /* Mouse activity cancels a pending park. */
    park_setup(true);
    park_tap(1u, 200.0f, 150.0f);
    drain_input_queue();
    park_tap(2u, 210.0f, 160.0f);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 209); /* restore */
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);
    assert(ra2_input_queue_count() == 1u);
    ra2_input_mouse_move(50.0f, 60.0f);
    assert(ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 50 && m.pt_y == 59);
    assert(ra2_input_queue_count() == 0u);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 50 && cy == 59);

    /* Mouse button after the park was consumed: cursor returns to the touch. */
    park_setup(true);
    park_tap(1u, 200.0f, 150.0f);
    drain_input_queue();
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == TEST_PARK_X && cy == TEST_PARK_Y);
    ra2_input_set_pointer_locked(true);
    ra2_input_mouse_button_at_cursor(0u, true);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 200 && cy == 150);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN && m.pt_x == 200 && m.pt_y == 150);
    ra2_input_mouse_button_at_cursor(0u, false);
    ra2_input_set_pointer_locked(false);
    drain_input_queue();

    /* Disabling cancels a pending park; setting survives re-init. */
    park_setup(true);
    park_tap(1u, 200.0f, 150.0f);
    assert(ra2_input_queue_count() == 4u);
    ra2_input_set_touch_park(false, TEST_PARK_X, TEST_PARK_Y);
    assert(ra2_input_queue_count() == 3u);
    ra2_input_set_touch_park(true, TEST_PARK_X, TEST_PARK_Y);
    assert(ra2_input_init(10.0f, 450u) == 0);
    assert(ra2_input_get_touch_park(NULL, NULL));
    park_tap(1u, 200.0f, 150.0f);
    assert(ra2_input_queue_count() == 4u);

    /* Drag end parks too. */
    drain_input_queue();
    touch_began(7u, 100.0f, 100.0f);
    ra2_touch_event_t mv = { 7u, RA2_TOUCH_MOVED, 160.0f, 140.0f, 5u };
    ra2_input_touch_event(&mv);
    touch_end(7u, 160.0f, 140.0f);
    while (ra2_input_queue_count() > 1u) assert(ra2_input_pop_message(&m));
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == TEST_PARK_X && m.pt_y == TEST_PARK_Y);

    /* Clamping and edge margin: four edges and four corners. */
    park_setup(true);
    {
        const int32_t M = RA2_TOUCH_PARK_EDGE_MARGIN;
        const int32_t R = 800 - 1 - M;
        const int32_t B = 600 - 1 - M;
        assert(M >= 16);
        const int32_t cases[][4] = {
            { 0,         300,      M,    300     }, /* left */
            { 799,       300,      R,    300     }, /* right */
            { 400,       0,        400,  M       }, /* top */
            { 400,       599,      400,  B       }, /* bottom */
            { 0,         0,        M,    M       }, /* top-left */
            { 799,       0,        R,    M       }, /* top-right */
            { 0,         599,      M,    B       }, /* bottom-left */
            { 799,       599,      R,    B       }, /* bottom-right */
            { -1,        -1,       M,    M       },
            { INT32_MIN + 1, INT32_MAX, M, B     },
            { INT32_MAX, INT32_MIN + 1, R, M     },
            { M - 1,     M - 1,    M,    M       },
            { M,         M,        M,    M       }, /* boundary: unchanged */
            { R,         B,        R,    B       }, /* boundary: unchanged */
            { R + 1,     B + 1,    R,    B       },
            { TEST_PARK_X, TEST_PARK_Y, TEST_PARK_X, TEST_PARK_Y }
        };
        for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
            park_setup(true);
            ra2_input_set_touch_park(true, cases[i][0], cases[i][1]);
            int32_t px = 0, py = 0;
            assert(ra2_input_get_touch_park(&px, &py));
            assert(px == cases[i][2] && py == cases[i][3]);
            park_tap(1u, 200.0f, 150.0f);
            assert(ra2_input_queue_count() == 4u);
            for (int k = 0; k < 3; ++k) assert(ra2_input_pop_message(&m));
            assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE);
            assert(m.pt_x == cases[i][2] && m.pt_y == cases[i][3]);
            assert(m.lparam == ra2_make_lparam(cases[i][2], cases[i][3]));
            ra2_input_get_cursor_pos(&cx, &cy);
            assert(cx == cases[i][2] && cy == cases[i][3]);
        }
    }

    /* Resolution change re-clamps, including an already queued park move. */
    park_setup(true);
    park_tap(1u, 200.0f, 150.0f);
    assert(ra2_video_set_mode(640, 480, RA2_PIXFMT_RGB565) == 0);
    {
        int32_t px = 0, py = 0;
        assert(ra2_input_get_touch_park(&px, &py));
        assert(px == 640 - 1 - RA2_TOUCH_PARK_EDGE_MARGIN && py == TEST_PARK_Y);
        assert(ra2_input_peek_message(&m, RA2_WM_MOUSEMOVE, RA2_WM_MOUSEMOVE, RA2_PM_REMOVE));
        drain_input_queue();
        ra2_input_get_cursor_pos(&cx, &cy);
        assert(cx == px && cy == py);
    }
    assert(ra2_video_set_mode(800, 600, RA2_PIXFMT_RGB565) == 0);

    /* Enabled without coordinates: treated as disabled, cancels pending park. */
    {
        const int32_t U = RA2_TOUCH_PARK_UNSET;
        const int32_t missing[][2] = { { U, U }, { U, TEST_PARK_Y }, { TEST_PARK_X, U } };
        for (size_t i = 0; i < sizeof(missing) / sizeof(missing[0]); ++i) {
            park_setup(true);
            park_tap(1u, 200.0f, 150.0f);
            assert(ra2_input_queue_count() == 4u);
            ra2_input_set_touch_park(true, missing[i][0], missing[i][1]);
            int32_t px = 0, py = 0;
            assert(!ra2_input_get_touch_park(&px, &py));
            assert(px == U && py == U);
            assert(ra2_input_queue_count() == 3u);
            drain_input_queue();
            park_tap(2u, 200.0f, 150.0f);
            assert(ra2_input_queue_count() == 3u);
            drain_input_queue();
            ra2_input_get_cursor_pos(&cx, &cy);
            assert(cx == 200 && cy == 150);
        }
    }

    /* Locked relative movement after parking starts at the last touch point. */
    park_setup(true);
    park_tap(1u, 200.0f, 150.0f);
    drain_input_queue();
    ra2_input_set_pointer_locked(true);
    ra2_input_mouse_move_relative(20.0f, 0.0f);
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx >= 218 && cx <= 222 && cy >= 148 && cy <= 152);
    assert(ra2_input_queue_count() == 1u); /* only the mouse's own move */
    drain_input_queue();
    ra2_input_set_pointer_locked(false);

    /* SetCursorPos cancels a pending park. */
    park_setup(true);
    park_tap(1u, 200.0f, 150.0f);
    ra2_input_set_cursor_pos(300, 300);
    assert(ra2_input_queue_count() == 3u);
    drain_input_queue();
    ra2_input_get_cursor_pos(&cx, &cy);
    assert(cx == 300 && cy == 300);

    ra2_input_set_touch_park(false, TEST_PARK_X, TEST_PARK_Y);
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    ra2_input_shutdown();
    ra2_video_shutdown();
}

/* Reverse registration: with no provider the host cursor is hidden; once the
 * runtime registers one, it is visible in mouse mode when win32_visible. */
static bool reg_provider(ra2_cursor_display_state_t *out) {
    out->idc = RA2_IDC_ARROW;
    out->game_x = 400;
    out->game_y = 300;
    out->show_count = 0;
    out->win32_visible = true;
    return true;
}

static void test_cursor_provider_registration(void) {
    assert(ra2_video_init(800, 600, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 800.0f, 600.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    ra2_input_set_cursor_state_provider(NULL);
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    assert(ra2_input_init(10.0f, 450u) == 0);
    ra2_host_cursor_overlay_t o;
    ra2_input_get_host_cursor_overlay(&o);
    assert(!o.visible);

    ra2_input_set_cursor_state_provider(reg_provider);
    ra2_input_get_host_cursor_overlay(&o);
    assert(o.visible && o.game_x == 400 && o.game_y == 300);

    /* Registration survives HAL re-init. */
    assert(ra2_input_init(10.0f, 450u) == 0);
    ra2_input_get_host_cursor_overlay(&o);
    assert(o.visible);

    ra2_input_set_cursor_state_provider(NULL);
    ra2_input_get_host_cursor_overlay(&o);
    assert(!o.visible);
    ra2_input_shutdown();
    ra2_video_shutdown();
}

static void test_touch_park_default_for(void) {
    const uint32_t sizes[][2] = {
        { 1024u, 768u },   /* Wine baseline */
        { 800u,  600u },   /* minimum */
        { 1280u, 720u },
        { 1920u, 1080u },
        { 800u,  1024u },
        { 1600u, 600u }
    };
    const int32_t want_x[] = { 935, 711, 1191, 1831, 711, 1511 };
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); ++i) {
        int32_t x = 0, y = 0;
        assert(ra2_input_touch_park_default_for(sizes[i][0], sizes[i][1], &x, &y));
        assert(x == want_x[i] && y == 121);
    }
    assert(ra2_input_touch_park_default_for(1024u, 768u, NULL, NULL));

    const uint32_t small[][2] = {
        { 0u, 0u }, { 640u, 480u }, { 799u, 600u }, { 800u, 599u },
        { 799u, 768u }, { 1024u, 599u }, { UINT32_MAX, 768u }
    };
    for (size_t i = 0; i < sizeof(small) / sizeof(small[0]); ++i) {
        int32_t x = 0, y = 0;
        assert(!ra2_input_touch_park_default_for(small[i][0], small[i][1], &x, &y));
        assert(x == RA2_TOUCH_PARK_UNSET && y == RA2_TOUCH_PARK_UNSET);
    }
    assert(!ra2_input_touch_park_default_for(640u, 480u, NULL, NULL));

    /* The suggested point is usable as a park target without being clamped. */
    park_setup(false);
    assert(ra2_video_set_mode(1024u, 768u, RA2_PIXFMT_RGB565) == 0);
    int32_t x = 0, y = 0;
    assert(ra2_input_touch_park_default_for(1024u, 768u, &x, &y));
    ra2_input_set_touch_park(true, x, y);
    int32_t px = 0, py = 0;
    assert(ra2_input_get_touch_park(&px, &py));
    assert(px == 935 && py == 121);

    ra2_input_set_touch_park(false, RA2_TOUCH_PARK_UNSET, RA2_TOUCH_PARK_UNSET);
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    ra2_input_shutdown();
    ra2_video_shutdown();
}

/* Stage 2c: HUD Home / standalone command hotkeys must atomically clear sticky
 * tactical modifiers (F-Atk Ctrl / F-Move Alt / Waypt Z) before queuing
 * WM_KEYDOWN('H'), carry US AT Set-1 scan codes + extended bit 24 on lParam,
 * and keep GetKeyState() synchronized per popped message across intra-frame
 * bursts. */
static void test_command_key_scan_codes_and_sync_key_state(void) {
    assert(ra2_video_init(1024, 768, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 1024.0f, 768.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    assert(ra2_input_init(10.0f, 450u) == 0);

    ra2_win32_msg_t m;

    /* 1) Sticky Force-Attack (Ctrl held) + Home command key tap:
     *    releases VK_CONTROL first so WWKeyboardClass sees unmodified 'H' (0x48),
     *    not Ctrl+H (0x248). */
    ra2_input_set_mode(RA2_INPUT_MODE_FORCE_ATTACK, true);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN &&
           m.wparam == RA2_VK_CONTROL && m.lparam == 0x001D0001u);
    assert((ra2_input_get_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) != 0);

    ra2_input_tap_command_key((uint8_t)'H', (uint32_t)'h');
    assert(ra2_input_get_mode() == RA2_INPUT_MODE_NORMAL);

    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP &&
           m.wparam == RA2_VK_CONTROL && m.lparam == 0xC01D0001u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN &&
           m.wparam == (uint32_t)'H' && m.lparam == 0x00230001u);
    assert((ra2_input_get_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) == 0);
    assert((ra2_input_get_key_state((uint8_t)'H') & (int16_t)0x8000) != 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_CHAR &&
           m.wparam == (uint32_t)'h' && m.lparam == 0x00230001u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP &&
           m.wparam == (uint32_t)'H' && m.lparam == 0xC0230001u);
    assert(ra2_input_queue_count() == 0u);
    assert((ra2_input_get_key_state((uint8_t)'H') & (int16_t)0x8000) == 0);

    /* 2) Sticky Force-Move (Alt held) + Home command key tap. */
    ra2_input_set_mode(RA2_INPUT_MODE_FORCE_MOVE, true);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN &&
           m.wparam == RA2_VK_MENU && m.lparam == 0x00380001u);
    ra2_input_tap_command_key((uint8_t)'H', (uint32_t)'h');
    assert(ra2_input_get_mode() == RA2_INPUT_MODE_NORMAL);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP &&
           m.wparam == RA2_VK_MENU && m.lparam == 0xC0380001u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN &&
           m.wparam == (uint32_t)'H' && (m.lparam & 0x40000000u) == 0u);
    assert((ra2_input_get_key_state(RA2_VK_MENU) & (int16_t)0x8000) == 0);
    drain_input_queue();

    /* 3) Stuck key down state: tap_command_key releases first so WM_KEYDOWN has
     *    bit 30 == 0 (WWKeyboardClass drops auto-repeat WM_KEYDOWN). */
    ra2_input_key_event((uint8_t)'H', true, (uint32_t)'h');
    drain_input_queue();
    assert((ra2_input_get_key_state((uint8_t)'H') & (int16_t)0x8000) != 0);
    ra2_input_tap_command_key((uint8_t)'H', (uint32_t)'h');
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP && m.wparam == (uint32_t)'H');
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN &&
           m.wparam == (uint32_t)'H' && (m.lparam & 0x40000000u) == 0u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_CHAR && m.wparam == (uint32_t)'h');
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP && m.wparam == (uint32_t)'H');
    assert(ra2_input_queue_count() == 0u);

    /* 4) Intra-frame GetKeyState snapshot synchronization:
     *    a) Home tap queued, then F-Atk toggled ON before the game thread pops:
     *       WM_KEYDOWN('H') must still observe VK_CONTROL == 0 via GetKeyState. */
    ra2_input_tap_command_key((uint8_t)'H', (uint32_t)'h');
    ra2_input_set_mode(RA2_INPUT_MODE_FORCE_ATTACK, true);
    assert((ra2_input_get_async_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) != 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.wparam == (uint32_t)'H');
    assert((ra2_input_get_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) == 0);
    assert((ra2_input_get_key_state((uint8_t)'H') & (int16_t)0x8000) != 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_CHAR);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP && m.wparam == (uint32_t)'H');
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.wparam == RA2_VK_CONTROL);
    assert((ra2_input_get_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) != 0);
    ra2_input_set_mode(RA2_INPUT_MODE_NORMAL, false);
    drain_input_queue();

    /*    b) Fast Ctrl+1 chord queued and released within a single frame:
     *       WM_KEYDOWN('1') must still observe VK_CONTROL held via GetKeyState. */
    ra2_input_key_event(RA2_VK_CONTROL, true, 0u);
    ra2_input_key_event((uint8_t)'1', true, (uint32_t)'1');
    ra2_input_key_event((uint8_t)'1', false, 0u);
    ra2_input_key_event(RA2_VK_CONTROL, false, 0u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.wparam == RA2_VK_CONTROL);
    assert((ra2_input_get_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) != 0);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN &&
           m.wparam == (uint32_t)'1' && m.lparam == 0x00020001u);
    assert((ra2_input_get_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) != 0);
    assert((ra2_input_get_key_state((uint8_t)'1') & (int16_t)0x8000) != 0);
    drain_input_queue();
    assert((ra2_input_get_key_state(RA2_VK_CONTROL) & (int16_t)0x8000) == 0);

    /* 5) lParam scan codes and extended flag (bit 24):
     *    VK_HOME (0x24 = LeftSidebarUp) is extended 0x0147, distinct from 'H' (0x48 = CenterBase). */
    ra2_input_key_event((uint8_t)'H', true, 0u);
    ra2_input_key_event((uint8_t)'H', true, 0u); /* repeat */
    ra2_input_key_event((uint8_t)'H', false, 0u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.lparam == 0x00230001u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.lparam == 0x40230001u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP   && m.lparam == 0xC0230001u);

    ra2_input_key_event(RA2_VK_HOME, true, 0u);
    ra2_input_key_event(RA2_VK_HOME, false, 0u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN &&
           m.wparam == RA2_VK_HOME && m.lparam == 0x01470001u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP &&
           m.wparam == RA2_VK_HOME && m.lparam == 0xC1470001u);

    ra2_input_key_event(RA2_VK_UP, true, 0u);
    ra2_input_key_event(RA2_VK_UP, false, 0u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.lparam == 0x01480001u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP   && m.lparam == 0xC1480001u);

    ra2_input_key_event(RA2_VK_ESCAPE, true, 0x1Bu);
    ra2_input_key_event(RA2_VK_ESCAPE, false, 0u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYDOWN && m.lparam == 0x00010001u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_CHAR    && m.lparam == 0x00010001u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_KEYUP   && m.lparam == 0xC0010001u);

    ra2_input_shutdown();
    ra2_video_shutdown();
}

/* Stage 2a/2b coordination: RA2 ToolTipManager's WM_MOUSEMOVE handler
 * (0x00724247) unconditionally kills & resets timer 0x54544950 on every
 * WM_MOUSEMOVE without checking whether (x, y) changed. Stationary hover,
 * sub-pixel micro-jitter, and idle touch park must not emit duplicate
 * WM_MOUSEMOVE messages for the same game pixel and modifier state. */
static void test_mousemove_dedup_for_tooltip_timer(void) {
    assert(ra2_video_init(1024, 768, RA2_PIXFMT_RGB565) == 0);
    ra2_viewport_t vp = { 1194.0f, 834.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);
    assert(ra2_input_init(10.0f, 450u) == 0);

    ra2_win32_msg_t m;
    float sx = 0.0f, sy = 0.0f;
    ra2_video_game_to_screen(512, 384, &sx, &sy);

    /* 1) Unlocked UIKit hover: stationary and sub-pixel jitter within the same
     *    game pixel queue only a single WM_MOUSEMOVE. */
    ra2_input_mouse_move(sx, sy);
    assert(ra2_input_queue_count() == 1u);
    ra2_input_mouse_move(sx, sy);
    ra2_input_mouse_move(sx + 0.15f, sy - 0.15f);
    assert(ra2_input_queue_count() == 1u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE &&
           m.pt_x == 512 && m.pt_y == 384);
    /* Even after the queue drains, staying on (512, 384) emits nothing. */
    ra2_input_mouse_move(sx - 0.10f, sy + 0.10f);
    assert(ra2_input_queue_count() == 0u);

    /* Crossing into the next game pixel emits exactly one new WM_MOUSEMOVE. */
    float sx2 = 0.0f, sy2 = 0.0f;
    ra2_video_game_to_screen(513, 384, &sx2, &sy2);
    ra2_input_mouse_move(sx2, sy2);
    assert(ra2_input_queue_count() == 1u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE &&
           m.pt_x == 513 && m.pt_y == 384);

    /* 2) Pointer-locked GCMouse relative deltas: zero and sub-pixel deltas
     *    staying within (513, 384) emit 0 duplicate WM_MOUSEMOVE messages. */
    ra2_input_set_pointer_locked(true);
    ra2_input_mouse_move_relative(0.0f, 0.0f);
    assert(ra2_input_queue_count() == 0u);
    ra2_input_mouse_move_relative(0.15f, 0.0f);
    ra2_input_mouse_move_relative(0.15f, -0.10f);
    assert(ra2_input_queue_count() == 0u);
    /* Accumulating across the pixel boundary emits 1 WM_MOUSEMOVE. */
    ra2_input_mouse_move_relative(1.0f, 0.0f);
    assert(ra2_input_queue_count() == 1u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE &&
           m.pt_x == 514 && m.pt_y == 384);
    ra2_input_set_pointer_locked(false);

    /* 3) Touch park queues a single park WM_MOUSEMOVE on lift and stays silent;
     *    subsequent mouse hover at the pre-park coordinate still emits a move
     *    because the game last received the park coordinate (935, 121). */
    int32_t px = 0, py = 0;
    assert(ra2_input_touch_park_default_for(1024u, 768u, &px, &py));
    ra2_input_set_touch_park(true, px, py);
    float tx = 0.0f, ty = 0.0f;
    ra2_video_game_to_screen(200, 150, &tx, &ty);
    ra2_input_touch_event(&(ra2_touch_event_t){ 91u, RA2_TOUCH_BEGAN, tx, ty, 100u });
    ra2_input_touch_event(&(ra2_touch_event_t){ 91u, RA2_TOUCH_ENDED, tx, ty, 140u });
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 200 && m.pt_y == 150);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONDOWN);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_LBUTTONUP);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 935 && m.pt_y == 121);
    assert(ra2_input_queue_count() == 0u);
    ra2_input_tick(1000u);
    assert(ra2_input_queue_count() == 0u);

    ra2_input_mouse_move(tx, ty);
    assert(ra2_input_queue_count() == 1u);
    assert(ra2_input_pop_message(&m) && m.msg == RA2_WM_MOUSEMOVE && m.pt_x == 200 && m.pt_y == 150);
    ra2_input_mouse_move(tx, ty);
    assert(ra2_input_queue_count() == 0u);

    ra2_input_set_touch_park(false, RA2_TOUCH_PARK_UNSET, RA2_TOUCH_PARK_UNSET);
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    ra2_input_shutdown();
    ra2_video_shutdown();
}

int main(void) {
    RUN_TEST(test_video_formats_and_present);
    RUN_TEST(test_video_held_frames_and_concurrency);
    RUN_TEST(test_video_coordinate_mapping);
    RUN_TEST(test_video_convert_simd_matches_scalar);
    RUN_TEST(test_audio_mixing_resampling_and_clamping);
    RUN_TEST(test_audio_one_shot_and_transport);
    RUN_TEST(test_input_touch_keyboard_and_peek);
    RUN_TEST(test_input_pointer_lock_single_source);
    RUN_TEST(test_input_hud_modes_and_keys);
    RUN_TEST(test_input_last_device);
    RUN_TEST(test_menu_coordinates_and_host_cursor);
    RUN_TEST(test_ipad_hud_and_key_release);
    RUN_TEST(test_input_message_time);
    RUN_TEST(test_cursor_provider_registration);
    RUN_TEST(test_touch_park);
    RUN_TEST(test_touch_park_default_for);
    RUN_TEST(test_command_key_scan_codes_and_sync_key_state);
    RUN_TEST(test_mousemove_dedup_for_tooltip_timer);
    RUN_TEST(test_monotonic_clock);
    printf("ALL %d HAL TESTS PASSED\n", g_tests_passed);
    return 0;
}
