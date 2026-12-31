#define _POSIX_C_SOURCE 200809L

#include "ra2_linux_sdl2.h"
#include "ra2_hal.h"

#include <SDL2/SDL.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    bool              running;
    bool              quit_requested;
    bool              audio_open;
    SDL_Window       *window;
    SDL_Renderer     *renderer;
    SDL_Texture      *texture;
    SDL_AudioDeviceID audio_dev;
    uint32_t          tex_w;
    uint32_t          tex_h;
    int               win_w;
    int               win_h;
    uint64_t          last_frame_seq;
    uint64_t          presented_count;
    char              dump_first_ppm[512];
    bool              first_ppm_dumped;
} ra2_sdl2_state_t;

static ra2_sdl2_state_t g_sdl = {0};

static void sdl_audio_callback(void *userdata, Uint8 *stream, int len) {
    (void)userdata;
    if (!stream || len <= 0) {
        return;
    }
    uint32_t frames = (uint32_t)len / 4u; /* stereo S16LE = 4 bytes/frame */
    if (frames > 0) {
        ra2_audio_render_frames((int16_t *)(void *)stream, frames);
    }
    uint32_t rem = (uint32_t)len - frames * 4u;
    if (rem > 0) {
        memset(stream + frames * 4u, 0, rem);
    }
}

static uint8_t sdl_scancode_to_vk(SDL_Scancode sc) {
    if (sc >= SDL_SCANCODE_A && sc <= SDL_SCANCODE_Z) {
        return (uint8_t)('A' + (sc - SDL_SCANCODE_A));
    }
    if (sc >= SDL_SCANCODE_1 && sc <= SDL_SCANCODE_9) {
        return (uint8_t)('1' + (sc - SDL_SCANCODE_1));
    }
    if (sc == SDL_SCANCODE_0) {
        return (uint8_t)'0';
    }
    if (sc >= SDL_SCANCODE_F1 && sc <= SDL_SCANCODE_F12) {
        return (uint8_t)(RA2_VK_F1 + (sc - SDL_SCANCODE_F1));
    }
    switch (sc) {
        case SDL_SCANCODE_RETURN:
        case SDL_SCANCODE_KP_ENTER:    return RA2_VK_RETURN;
        case SDL_SCANCODE_ESCAPE:      return RA2_VK_ESCAPE;
        case SDL_SCANCODE_BACKSPACE:   return RA2_VK_BACK;
        case SDL_SCANCODE_TAB:         return RA2_VK_TAB;
        case SDL_SCANCODE_SPACE:       return RA2_VK_SPACE;
        case SDL_SCANCODE_LSHIFT:
        case SDL_SCANCODE_RSHIFT:      return RA2_VK_SHIFT;
        case SDL_SCANCODE_LCTRL:
        case SDL_SCANCODE_RCTRL:       return RA2_VK_CONTROL;
        case SDL_SCANCODE_LALT:
        case SDL_SCANCODE_RALT:        return RA2_VK_MENU;
        case SDL_SCANCODE_LEFT:        return RA2_VK_LEFT;
        case SDL_SCANCODE_UP:          return RA2_VK_UP;
        case SDL_SCANCODE_RIGHT:       return RA2_VK_RIGHT;
        case SDL_SCANCODE_DOWN:        return RA2_VK_DOWN;
        case SDL_SCANCODE_DELETE:      return RA2_VK_DELETE;
        case SDL_SCANCODE_HOME:        return 0x24u; /* VK_HOME */
        case SDL_SCANCODE_END:         return 0x23u; /* VK_END */
        case SDL_SCANCODE_PAGEUP:      return 0x21u; /* VK_PRIOR */
        case SDL_SCANCODE_PAGEDOWN:    return 0x22u; /* VK_NEXT */
        case SDL_SCANCODE_INSERT:      return 0x2Du; /* VK_INSERT */
        case SDL_SCANCODE_PAUSE:       return 0x13u; /* VK_PAUSE */
        case SDL_SCANCODE_CAPSLOCK:    return 0x14u; /* VK_CAPITAL */
        case SDL_SCANCODE_MINUS:       return 0xBDu; /* VK_OEM_MINUS */
        case SDL_SCANCODE_EQUALS:      return 0xBBu; /* VK_OEM_PLUS */
        case SDL_SCANCODE_LEFTBRACKET: return 0xDBu; /* VK_OEM_4 */
        case SDL_SCANCODE_RIGHTBRACKET:return 0xDDu; /* VK_OEM_6 */
        case SDL_SCANCODE_BACKSLASH:   return 0xDCu; /* VK_OEM_5 */
        case SDL_SCANCODE_SEMICOLON:   return 0xBAu; /* VK_OEM_1 */
        case SDL_SCANCODE_APOSTROPHE:  return 0xDEu; /* VK_OEM_7 */
        case SDL_SCANCODE_GRAVE:       return 0xC0u; /* VK_OEM_3 */
        case SDL_SCANCODE_COMMA:       return 0xBCu; /* VK_OEM_COMMA */
        case SDL_SCANCODE_PERIOD:      return 0xBEu; /* VK_OEM_PERIOD */
        case SDL_SCANCODE_SLASH:       return 0xBFu; /* VK_OEM_2 */
        case SDL_SCANCODE_KP_0:        return 0x60u;
        case SDL_SCANCODE_KP_1:        return 0x61u;
        case SDL_SCANCODE_KP_2:        return 0x62u;
        case SDL_SCANCODE_KP_3:        return 0x63u;
        case SDL_SCANCODE_KP_4:        return 0x64u;
        case SDL_SCANCODE_KP_5:        return 0x65u;
        case SDL_SCANCODE_KP_6:        return 0x66u;
        case SDL_SCANCODE_KP_7:        return 0x67u;
        case SDL_SCANCODE_KP_8:        return 0x68u;
        case SDL_SCANCODE_KP_9:        return 0x69u;
        default:                       return 0u;
    }
}

static uint32_t sdl_key_to_char(const SDL_KeyboardEvent *kev) {
    SDL_Keycode sym = kev->keysym.sym;
    if (sym >= 0x20 && sym <= 0x7E) {
        if ((kev->keysym.mod & KMOD_SHIFT) && sym >= 'a' && sym <= 'z') {
            return (uint32_t)(sym - 'a' + 'A');
        }
        return (uint32_t)sym;
    }
    if (sym == SDLK_RETURN || sym == SDLK_KP_ENTER) return '\r';
    if (sym == SDLK_BACKSPACE) return '\b';
    if (sym == SDLK_TAB) return '\t';
    return 0u;
}

static void sync_viewport(int w, int h) {
    if (w <= 0) w = 1;
    if (h <= 0) h = 1;
    g_sdl.win_w = w;
    g_sdl.win_h = h;
    ra2_viewport_t vp;
    ra2_video_get_viewport(&vp);
    vp.screen_width = (float)w;
    vp.screen_height = (float)h;
    if (vp.zoom < 1.0f) vp.zoom = 1.0f;
    ra2_video_set_viewport(&vp);
}

static int ensure_texture(uint32_t w, uint32_t h) {
    if (g_sdl.texture && g_sdl.tex_w == w && g_sdl.tex_h == h) {
        return 0;
    }
    if (g_sdl.texture) {
        SDL_DestroyTexture(g_sdl.texture);
        g_sdl.texture = NULL;
    }
    /* Little-endian BGRA8888 matches SDL_PIXELFORMAT_ARGB8888 on x86_64/aarch64 */
    g_sdl.texture = SDL_CreateTexture(
        g_sdl.renderer,
        SDL_PIXELFORMAT_ARGB8888,
        SDL_TEXTUREACCESS_STREAMING,
        (int)w,
        (int)h);
    if (!g_sdl.texture) {
        return -1;
    }
    g_sdl.tex_w = w;
    g_sdl.tex_h = h;
    return 0;
}

static int write_ppm_from_view(const char *path, const ra2_frame_view_t *fv) {
    if (!path || !fv || !fv->bgra_pixels || fv->width == 0 || fv->height == 0) {
        return -1;
    }
    FILE *fp = fopen(path, "wb");
    if (!fp) {
        return -1;
    }
    fprintf(fp, "P6\n%u %u\n255\n", fv->width, fv->height);
    uint8_t *row = (uint8_t *)malloc((size_t)fv->width * 3u);
    if (!row) {
        fclose(fp);
        return -1;
    }
    for (uint32_t y = 0; y < fv->height; ++y) {
        const uint8_t *src = fv->bgra_pixels + (size_t)y * fv->pitch;
        for (uint32_t x = 0; x < fv->width; ++x) {
            row[x * 3u + 0u] = src[x * 4u + 2u]; /* R */
            row[x * 3u + 1u] = src[x * 4u + 1u]; /* G */
            row[x * 3u + 2u] = src[x * 4u + 0u]; /* B */
        }
        if (fwrite(row, 1, (size_t)fv->width * 3u, fp) != (size_t)fv->width * 3u) {
            free(row);
            fclose(fp);
            return -1;
        }
    }
    free(row);
    fclose(fp);
    return 0;
}

void ra2_linux_sdl2_default_config(ra2_linux_sdl2_config_t *out_cfg) {
    if (!out_cfg) return;
    memset(out_cfg, 0, sizeof(*out_cfg));
    out_cfg->title = "RA2 iPad HAL (Linux/QEMU SDL2)";
    out_cfg->window_width = 0;
    out_cfg->window_height = 0;
    out_cfg->enable_audio = true;
    out_cfg->resizable = true;
    out_cfg->dump_first_ppm = NULL;
}

int ra2_linux_sdl2_start(const ra2_linux_sdl2_config_t *cfg) {
    if (g_sdl.running) {
        return 0;
    }
    ra2_linux_sdl2_config_t local_cfg;
    if (cfg) {
        local_cfg = *cfg;
    } else {
        ra2_linux_sdl2_default_config(&local_cfg);
    }

    Uint32 init_flags = SDL_INIT_VIDEO | SDL_INIT_EVENTS;
    if (local_cfg.enable_audio) {
        init_flags |= SDL_INIT_AUDIO;
    }
    if (SDL_Init(init_flags) != 0) {
        fprintf(stderr, "[ra2_linux_sdl2] SDL_Init failed: %s\n", SDL_GetError());
        return -1;
    }

    uint32_t gw = 0, gh = 0;
    ra2_video_get_size(&gw, &gh, NULL);
    int win_w = (int)(local_cfg.window_width ? local_cfg.window_width : (gw ? gw : 1024u));
    int win_h = (int)(local_cfg.window_height ? local_cfg.window_height : (gh ? gh : 768u));

    Uint32 win_flags = SDL_WINDOW_SHOWN;
    if (local_cfg.resizable) {
        win_flags |= SDL_WINDOW_RESIZABLE;
    }

    g_sdl.window = SDL_CreateWindow(
        local_cfg.title ? local_cfg.title : "RA2 iPad HAL (Linux/QEMU SDL2)",
        SDL_WINDOWPOS_CENTERED,
        SDL_WINDOWPOS_CENTERED,
        win_w,
        win_h,
        win_flags);
    if (!g_sdl.window) {
        fprintf(stderr, "[ra2_linux_sdl2] SDL_CreateWindow failed: %s\n", SDL_GetError());
        SDL_Quit();
        return -2;
    }

    g_sdl.renderer = SDL_CreateRenderer(
        g_sdl.window, -1, SDL_RENDERER_ACCELERATED | SDL_RENDERER_PRESENTVSYNC);
    if (!g_sdl.renderer) {
        g_sdl.renderer = SDL_CreateRenderer(g_sdl.window, -1, SDL_RENDERER_SOFTWARE);
    }
    if (!g_sdl.renderer) {
        fprintf(stderr, "[ra2_linux_sdl2] SDL_CreateRenderer failed: %s\n", SDL_GetError());
        SDL_DestroyWindow(g_sdl.window);
        g_sdl.window = NULL;
        SDL_Quit();
        return -3;
    }

    sync_viewport(win_w, win_h);

    if (local_cfg.enable_audio) {
        SDL_AudioSpec want;
        SDL_AudioSpec have;
        SDL_zero(want);
        want.freq = (int)ra2_audio_get_output_rate();
        if (want.freq <= 0) want.freq = (int)RA2_AUDIO_DEFAULT_RATE;
        want.format = AUDIO_S16LSB;
        want.channels = 2;
        want.samples = 1024;
        want.callback = sdl_audio_callback;
        g_sdl.audio_dev = SDL_OpenAudioDevice(NULL, 0, &want, &have, 0);
        if (g_sdl.audio_dev != 0) {
            g_sdl.audio_open = true;
            SDL_PauseAudioDevice(g_sdl.audio_dev, 0);
        } else {
            fprintf(stderr, "[ra2_linux_sdl2] warning: SDL_OpenAudioDevice failed: %s\n", SDL_GetError());
        }
    }

    g_sdl.dump_first_ppm[0] = '\0';
    g_sdl.first_ppm_dumped = false;
    if (local_cfg.dump_first_ppm && local_cfg.dump_first_ppm[0] != '\0') {
        snprintf(g_sdl.dump_first_ppm, sizeof(g_sdl.dump_first_ppm), "%s", local_cfg.dump_first_ppm);
    }

    g_sdl.last_frame_seq = 0;
    g_sdl.presented_count = 0;
    g_sdl.quit_requested = false;
    g_sdl.running = true;
    /* Linux default input device is the mouse (also the HAL default). */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    ra2_input_set_app_active(true);
    return 0;
}

bool ra2_linux_sdl2_poll(void) {
    if (!g_sdl.running) {
        return false;
    }

    SDL_Event ev;
    while (SDL_PollEvent(&ev)) {
        switch (ev.type) {
            case SDL_QUIT:
                g_sdl.quit_requested = true;
                ra2_input_post_quit(0);
                break;
            case SDL_WINDOWEVENT:
                if (ev.window.event == SDL_WINDOWEVENT_SIZE_CHANGED ||
                    ev.window.event == SDL_WINDOWEVENT_RESIZED) {
                    sync_viewport(ev.window.data1, ev.window.data2);
                } else if (ev.window.event == SDL_WINDOWEVENT_FOCUS_GAINED) {
                    ra2_input_set_app_active(true);
                } else if (ev.window.event == SDL_WINDOWEVENT_FOCUS_LOST) {
                    ra2_input_set_app_active(false);
                }
                break;
            case SDL_MOUSEMOTION:
                ra2_input_mouse_move((float)ev.motion.x, (float)ev.motion.y);
                break;
            case SDL_MOUSEBUTTONDOWN:
            case SDL_MOUSEBUTTONUP: {
                bool down = (ev.type == SDL_MOUSEBUTTONDOWN);
                uint8_t btn = 0;
                if (ev.button.button == SDL_BUTTON_LEFT) btn = 0;
                else if (ev.button.button == SDL_BUTTON_RIGHT) btn = 1;
                else if (ev.button.button == SDL_BUTTON_MIDDLE) btn = 2;
                else break;
                ra2_input_mouse_button(btn, down, (float)ev.button.x, (float)ev.button.y);
                break;
            }
            case SDL_MOUSEWHEEL: {
                int mx = 0, my = 0;
                SDL_GetMouseState(&mx, &my);
                ra2_input_mouse_wheel(ev.wheel.y * 120, (float)mx, (float)my);
                break;
            }
            case SDL_KEYDOWN:
            case SDL_KEYUP: {
                uint8_t vk = sdl_scancode_to_vk(ev.key.keysym.scancode);
                if (vk != 0) {
                    bool down = (ev.type == SDL_KEYDOWN);
                    uint32_t ch = down ? sdl_key_to_char(&ev.key) : 0u;
                    ra2_input_key_event(vk, down, ch);
                }
                break;
            }
            default:
                break;
        }
    }

    ra2_hal_tick();

    ra2_frame_view_t fv;
    if (ra2_video_acquire_frame(&fv)) {
        if (fv.frame_seq != g_sdl.last_frame_seq && fv.bgra_pixels && fv.width > 0 && fv.height > 0) {
            if (ensure_texture(fv.width, fv.height) == 0) {
                SDL_UpdateTexture(g_sdl.texture, NULL, fv.bgra_pixels, (int)fv.pitch);

                float nx = 0.0f, ny = 0.0f, nw = 1.0f, nh = 1.0f;
                ra2_video_get_aspect_fit_norm(&nx, &ny, &nw, &nh);
                SDL_Rect dst;
                dst.x = (int)(nx * (float)g_sdl.win_w + 0.5f);
                dst.y = (int)(ny * (float)g_sdl.win_h + 0.5f);
                dst.w = (int)(nw * (float)g_sdl.win_w + 0.5f);
                dst.h = (int)(nh * (float)g_sdl.win_h + 0.5f);

                SDL_SetRenderDrawColor(g_sdl.renderer, 0, 0, 0, 255);
                SDL_RenderClear(g_sdl.renderer);
                SDL_RenderCopy(g_sdl.renderer, g_sdl.texture, NULL, &dst);
                SDL_RenderPresent(g_sdl.renderer);

                g_sdl.last_frame_seq = fv.frame_seq;
                g_sdl.presented_count++;

                if (!g_sdl.first_ppm_dumped && g_sdl.dump_first_ppm[0] != '\0') {
                    if (write_ppm_from_view(g_sdl.dump_first_ppm, &fv) == 0) {
                        g_sdl.first_ppm_dumped = true;
                    }
                }
            }
        }
        ra2_video_release_frame();
    }

    return !g_sdl.quit_requested;
}

int ra2_linux_sdl2_dump_ppm(const char *path) {
    ra2_frame_view_t fv;
    if (!ra2_video_acquire_frame(&fv)) {
        return -1;
    }
    int rc = write_ppm_from_view(path, &fv);
    ra2_video_release_frame();
    return rc;
}

uint64_t ra2_linux_sdl2_presented_frames(void) {
    return g_sdl.presented_count;
}

bool ra2_linux_sdl2_is_running(void) {
    return g_sdl.running;
}

void ra2_linux_sdl2_stop(void) {
    if (!g_sdl.running) {
        return;
    }
    if (g_sdl.audio_open) {
        SDL_CloseAudioDevice(g_sdl.audio_dev);
        g_sdl.audio_dev = 0;
        g_sdl.audio_open = false;
    }
    if (g_sdl.texture) {
        SDL_DestroyTexture(g_sdl.texture);
        g_sdl.texture = NULL;
    }
    if (g_sdl.renderer) {
        SDL_DestroyRenderer(g_sdl.renderer);
        g_sdl.renderer = NULL;
    }
    if (g_sdl.window) {
        SDL_DestroyWindow(g_sdl.window);
        g_sdl.window = NULL;
    }
    SDL_Quit();
    g_sdl.running = false;
}
