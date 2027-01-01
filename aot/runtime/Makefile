ARCH      ?= x86_64
USE_SDL2  ?= 1

ifeq ($(ARCH),aarch64)
  CC          := aarch64-linux-gnu-gcc
  AR          := aarch64-linux-gnu-ar
  SF_BUILD    := ../third_party/softfloat-3e/build/Linux-AArch64-GCC
  OUT_DIR     ?= ../bin/aarch64
  OBJ_DIR     ?= ../bin/obj-aarch64
  LIFTED_LIB  ?= ../lifted/aarch64/libra2_lifted.a
  SDL2_CFLAGS := $(shell PKG_CONFIG_PATH=/usr/lib/aarch64-linux-gnu/pkgconfig pkg-config --cflags sdl2 2>/dev/null)
  SDL2_LIBS   := $(shell PKG_CONFIG_PATH=/usr/lib/aarch64-linux-gnu/pkgconfig pkg-config --libs sdl2 2>/dev/null)
  RUNNER_RUN  ?= qemu-aarch64 -L /usr/aarch64-linux-gnu
else
  CC          := gcc
  AR          := ar
  SF_BUILD    := ../third_party/softfloat-3e/build/Linux-x86_64-GCC
  OUT_DIR     ?= ../bin
  OBJ_DIR     ?= ../bin/obj-x86_64
  LIFTED_LIB  ?= ../lifted/libra2_lifted.a
  SDL2_CFLAGS := $(shell pkg-config --cflags sdl2 2>/dev/null)
  SDL2_LIBS   := $(shell pkg-config --libs sdl2 2>/dev/null)
  RUNNER_RUN  :=
endif

SF_INC := ../third_party/softfloat-3e/source/include
SF_LIB := $(SF_BUILD)/softfloat.a

OPT     ?= -O2
HAL_DIR   := ../hal
LINUX_DIR := ../../targets/linux

CFLAGS  := -std=c11 $(OPT) -g -Wall -Wextra -Wno-unused-parameter -I. -I$(HAL_DIR) -I$(SF_INC) -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN
LDFLAGS := -pthread -lm

ifeq ($(USE_SDL2),1)
  CFLAGS  += -DRA2_USE_SDL2 -I$(LINUX_DIR) $(SDL2_CFLAGS)
  LDFLAGS += $(SDL2_LIBS)
endif

CTX_SRCS ?= ra2_ctx_ucontext.c
RT_SRCS  := loader.c dispatch.c x87_fpu.c win32_shim.c win32_dialog.c com_hle.c blowfish.c guest_threads.c ra2_log.c ra2_aot.c ra2_fs.c ra2_bridge_client.c $(CTX_SRCS)
HAL_SRCS := $(HAL_DIR)/ra2_hal.c $(HAL_DIR)/ra2_hal_video.c $(HAL_DIR)/ra2_hal_audio.c $(HAL_DIR)/ra2_hal_input.c
SDL_SRCS := $(if $(filter 1,$(USE_SDL2)),$(LINUX_DIR)/ra2_linux_sdl2.c,)

RT_OBJS  := $(patsubst %.c,$(OBJ_DIR)/rt_%.o,$(RT_SRCS))
HAL_OBJS := $(patsubst $(HAL_DIR)/%.c,$(OBJ_DIR)/hal_%.o,$(HAL_SRCS))
SDL_OBJS := $(patsubst $(LINUX_DIR)/%.c,$(OBJ_DIR)/sdl_%.o,$(SDL_SRCS))

HAS_LIFTED := $(wildcard $(LIFTED_LIB))
ifeq ($(HAS_LIFTED),)
  LIFTED_INPUT := $(OBJ_DIR)/lifted_stub.o
else
  LIFTED_INPUT := $(LIFTED_LIB)
endif

RUNNER := $(OUT_DIR)/ra2_aot_runner

.PHONY: all softfloat test test-aarch64 clean release ctx-test ctx-test-aarch64 lib-test lib-test-aarch64 cpu-speed-test

# Release: runtime at -O2 (default already), quiet logs unless RA2_LOG is set.
release:
	$(MAKE) OPT=-O2 all

all: softfloat $(RUNNER)

softfloat:
	@if [ ! -f "$(SF_LIB)" ]; then ../tools/setup_softfloat.sh $(ARCH); fi

$(OBJ_DIR) $(OUT_DIR):
	mkdir -p $@

$(OBJ_DIR)/rt_%.o: %.c | $(OBJ_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(OBJ_DIR)/hal_%.o: $(HAL_DIR)/%.c | $(OBJ_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(OBJ_DIR)/sdl_%.o: $(LINUX_DIR)/%.c | $(OBJ_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(OBJ_DIR)/lifted_stub.o: lifted_stub.c | $(OBJ_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(RUNNER): $(RT_OBJS) $(HAL_OBJS) $(SDL_OBJS) $(LIFTED_INPUT) $(SF_LIB) | $(OUT_DIR)
	$(CC) $(CFLAGS) -o $@ $(RT_OBJS) $(HAL_OBJS) $(SDL_OBJS) $(LIFTED_INPUT) $(SF_LIB) $(LDFLAGS)

test: all
	SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy $(RUNNER_RUN) $(RUNNER) --smoke

test-aarch64:
	$(MAKE) ARCH=aarch64 USE_SDL2=$(USE_SDL2) test

clean:
	rm -rf ../bin/obj-x86_64 ../bin/obj-aarch64 ../bin/ra2_aot_runner ../bin/aarch64

# Context-switch tests. Outputs go to /tmp so the repository stays clean.
CTX_TEST_DIR ?= /tmp/ra2-ctx-test

ctx-test:
	mkdir -p $(CTX_TEST_DIR)
	gcc -std=c11 -O2 -Wall -Wextra -I. tests/test_ra2_ctx.c tests/test_ra2_ctx_regs_x86_64.S ra2_ctx_ucontext.c -o $(CTX_TEST_DIR)/test_ra2_ctx_x86_64
	$(CTX_TEST_DIR)/test_ra2_ctx_x86_64

ctx-test-aarch64:
	mkdir -p $(CTX_TEST_DIR)
	aarch64-linux-gnu-gcc -std=c11 -O2 -Wall -Wextra -DRA2_CTX_ASM -I. tests/test_ra2_ctx.c tests/test_ra2_ctx_regs_aarch64.S ra2_ctx_aarch64.S -o $(CTX_TEST_DIR)/test_ra2_ctx_aarch64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(CTX_TEST_DIR)/test_ra2_ctx_aarch64

# Library-entry unit tests (no game files). Built against lifted_stub.
LIB_TEST_DIR ?= /tmp/ra2-lib-test
LIB_TEST_RT_NOSTUB = dispatch.c x87_fpu.c win32_shim.c win32_dialog.c com_hle.c blowfish.c guest_threads.c ra2_log.c ra2_aot.c ra2_fs.c $(HAL_DIR)/ra2_hal.c $(HAL_DIR)/ra2_hal_video.c $(HAL_DIR)/ra2_hal_audio.c $(HAL_DIR)/ra2_hal_input.c
LIB_TEST_RT = $(LIB_TEST_RT_NOSTUB) lifted_stub.c
LIB_TEST_CF = -std=c11 -O2 -g -Wall -Wextra -Wno-unused-parameter -I. -I$(HAL_DIR) -I../third_party/softfloat-3e/source/include -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN

lib-test: softfloat
	mkdir -p $(LIB_TEST_DIR)
	gcc $(LIB_TEST_CF) tests/test_ra2_stop_poll.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_stop_poll
	gcc $(LIB_TEST_CF) tests/test_ra2_aot_run.c $(LIB_TEST_RT) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_aot_run
	gcc $(LIB_TEST_CF) tests/test_ra2_aot_fatal.c $(LIB_TEST_RT) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_aot_fatal
	gcc $(LIB_TEST_CF) tests/test_ra2_aot_coro_fatal.c $(LIB_TEST_RT) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_aot_coro_fatal
	gcc $(LIB_TEST_CF) tests/test_ra2_aot_multirun.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_aot_multirun
	gcc $(LIB_TEST_CF) tests/test_ra2_dialog.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_dialog
	gcc $(LIB_TEST_CF) tests/test_ra2_score_dismiss.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_score_dismiss
	gcc $(LIB_TEST_CF) tests/test_ra2_dialog_invalidate.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_dialog_invalidate
	gcc $(LIB_TEST_CF) tests/test_ra2_showcursor.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_showcursor
	gcc $(LIB_TEST_CF) tests/test_ra2_cursor_state.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -Wl,--wrap=ra2_input_set_cursor_state_provider -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_cursor_state
	gcc $(LIB_TEST_CF) tests/test_ra2_sysmetrics.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_sysmetrics
	gcc $(LIB_TEST_CF) tests/test_ra2_foreground.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_foreground
	gcc $(LIB_TEST_CF) tests/test_ra2_named_mutex.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_named_mutex
	gcc $(LIB_TEST_CF) tests/test_ra2_named_mutex_shared.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_named_mutex_shared
	gcc $(LIB_TEST_CF) tests/test_ra2_wfmo_unknown.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_wfmo_unknown
	gcc $(LIB_TEST_CF) tests/test_ra2_dsound.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_dsound
	gcc $(LIB_TEST_CF) tests/test_ra2_audio_wait.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_audio_wait
	$(LIB_TEST_DIR)/test_ra2_stop_poll
	$(LIB_TEST_DIR)/test_ra2_aot_run
	$(LIB_TEST_DIR)/test_ra2_dsound
	$(LIB_TEST_DIR)/test_ra2_audio_wait
	$(LIB_TEST_DIR)/test_ra2_aot_fatal
	$(LIB_TEST_DIR)/test_ra2_aot_coro_fatal
	$(LIB_TEST_DIR)/test_ra2_aot_multirun
	$(LIB_TEST_DIR)/test_ra2_dialog
	$(LIB_TEST_DIR)/test_ra2_score_dismiss
	$(LIB_TEST_DIR)/test_ra2_dialog_invalidate
	$(LIB_TEST_DIR)/test_ra2_showcursor
	$(LIB_TEST_DIR)/test_ra2_cursor_state
	$(LIB_TEST_DIR)/test_ra2_sysmetrics
	$(LIB_TEST_DIR)/test_ra2_foreground
	$(LIB_TEST_DIR)/test_ra2_named_mutex
	$(LIB_TEST_DIR)/test_ra2_named_mutex_shared
	$(LIB_TEST_DIR)/test_ra2_wfmo_unknown
	gcc $(LIB_TEST_CF) tests/test_ra2_div_zero.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_div_zero
	$(LIB_TEST_DIR)/test_ra2_div_zero
	gcc $(LIB_TEST_CF) tests/test_ra2_keyboard.c $(LIB_TEST_RT) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_keyboard
	$(LIB_TEST_DIR)/test_ra2_keyboard
	gcc $(LIB_TEST_CF) tests/test_ra2_touch_hide_cursor.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_touch_hide_cursor
	$(LIB_TEST_DIR)/test_ra2_touch_hide_cursor
	gcc $(LIB_TEST_CF) tests/test_ra2_tooltip_timer.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_tooltip_timer
	$(LIB_TEST_DIR)/test_ra2_tooltip_timer
	gcc $(LIB_TEST_CF) tests/test_ra2_win32_tls_valloc.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_win32_tls_valloc
	$(LIB_TEST_DIR)/test_ra2_win32_tls_valloc

lib-test-aarch64:
	$(MAKE) ARCH=aarch64 softfloat
	$(MAKE) ARCH=aarch64 SF_LIB=../third_party/softfloat-3e/build/Linux-AArch64-GCC/softfloat.a lib-test-a64-build
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_stop_poll_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_aot_run_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_dsound_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_audio_wait_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_aot_fatal_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_aot_coro_fatal_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_aot_multirun_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_dialog_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_score_dismiss_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_dialog_invalidate_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_showcursor_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_cursor_state_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_sysmetrics_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_foreground_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_named_mutex_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_named_mutex_shared_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_wfmo_unknown_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_div_zero_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_keyboard_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_touch_hide_cursor_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_tooltip_timer_a64
	qemu-aarch64 -L /usr/aarch64-linux-gnu $(LIB_TEST_DIR)/test_ra2_win32_tls_valloc_a64

lib-test-a64-build:
	mkdir -p $(LIB_TEST_DIR)
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_stop_poll.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_stop_poll_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_dsound.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_dsound_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_audio_wait.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_audio_wait_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_aot_run.c $(LIB_TEST_RT) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_aot_run_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_aot_fatal.c $(LIB_TEST_RT) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_aot_fatal_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_aot_coro_fatal.c $(LIB_TEST_RT) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_aot_coro_fatal_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_aot_multirun.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_aot_multirun_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_dialog.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_dialog_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_score_dismiss.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_score_dismiss_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_dialog_invalidate.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_dialog_invalidate_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_showcursor.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_showcursor_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_cursor_state.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -Wl,--wrap=ra2_input_set_cursor_state_provider -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_cursor_state_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_sysmetrics.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_sysmetrics_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_foreground.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_foreground_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_named_mutex.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_named_mutex_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_named_mutex_shared.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_named_mutex_shared_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_wfmo_unknown.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_wfmo_unknown_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_div_zero.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_div_zero_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_keyboard.c $(LIB_TEST_RT) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_keyboard_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_touch_hide_cursor.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_touch_hide_cursor_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_tooltip_timer.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_tooltip_timer_a64
	aarch64-linux-gnu-gcc $(LIB_TEST_CF) tests/test_ra2_win32_tls_valloc.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_win32_tls_valloc_a64

# fn_005cafc0 divide-by-zero regression. Needs the real lifted library:
#   make cpu-speed-test [ARCH=aarch64] LIFTED_LIB=/path/to/libra2_lifted.a
cpu-speed-test: softfloat
	@test -f "$(LIFTED_LIB)" || { echo "cpu-speed-test: LIFTED_LIB not found: $(LIFTED_LIB)"; exit 2; }
	mkdir -p $(LIB_TEST_DIR)
	$(CC) $(LIB_TEST_CF) -Wl,--wrap=ra2_hal_time_ns tests/test_ra2_cpu_speed.c $(LIB_TEST_RT_NOSTUB) ra2_ctx_ucontext.c $(LIFTED_LIB) $(SF_LIB) -pthread -lm -o $(LIB_TEST_DIR)/test_ra2_cpu_speed_$(ARCH)
	$(RUNNER_RUN) $(LIB_TEST_DIR)/test_ra2_cpu_speed_$(ARCH)
