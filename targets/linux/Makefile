CC       ?= cc
AR       ?= ar
CFLAGS   ?= -std=c11 -Wall -Wextra -Werror -O2 -g
HAL_DIR  := ../../aot/hal
HAL_INC  := -I$(HAL_DIR)
SDL2_CFLAGS := $(shell sdl2-config --cflags)
SDL2_LIBS   := $(shell sdl2-config --libs)
HAL_LIB     := $(HAL_DIR)/libra2_ipad_hal.a
HAL_LIB_A64 := $(HAL_DIR)/aarch64/libra2_ipad_hal.a

.PHONY: all test clean cross cross-test

all: libra2_linux_sdl2.a

$(HAL_LIB):
	$(MAKE) -C $(HAL_DIR) CC=$(CC) AR=$(AR)

ra2_linux_sdl2.o: ra2_linux_sdl2.c ra2_linux_sdl2.h $(HAL_DIR)/ra2_hal.h
	$(CC) $(CFLAGS) $(HAL_INC) $(SDL2_CFLAGS) -c -o $@ $<

libra2_linux_sdl2.a: ra2_linux_sdl2.o
	$(AR) rcs $@ $^

test_sdl2_frontend: test_sdl2_frontend.c libra2_linux_sdl2.a $(HAL_LIB)
	$(CC) $(CFLAGS) $(HAL_INC) $(SDL2_CFLAGS) -o $@ test_sdl2_frontend.c libra2_linux_sdl2.a $(HAL_LIB) $(SDL2_LIBS) -lpthread -lm

test: test_sdl2_frontend
	SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy ./test_sdl2_frontend

clean:
	rm -f ra2_linux_sdl2.o libra2_linux_sdl2.a test_sdl2_frontend
	rm -rf aarch64

CROSS_CC ?= aarch64-linux-gnu-gcc
CROSS_AR ?= aarch64-linux-gnu-ar
QEMU     ?= qemu-aarch64 -L /usr/aarch64-linux-gnu

cross:
	$(MAKE) -C $(HAL_DIR) cross CROSS_CC=$(CROSS_CC) CROSS_AR=$(CROSS_AR)
	mkdir -p aarch64
	$(CROSS_CC) $(CFLAGS) $(HAL_INC) $$(aarch64-linux-gnu-pkg-config --cflags sdl2) -c -o aarch64/ra2_linux_sdl2.o ra2_linux_sdl2.c
	$(CROSS_AR) rcs aarch64/libra2_linux_sdl2.a aarch64/ra2_linux_sdl2.o

cross-test: cross
	$(CROSS_CC) $(CFLAGS) $(HAL_INC) $$(aarch64-linux-gnu-pkg-config --cflags sdl2) -o aarch64/test_sdl2_frontend test_sdl2_frontend.c aarch64/libra2_linux_sdl2.a $(HAL_LIB_A64) $$(aarch64-linux-gnu-pkg-config --libs sdl2) -lpthread -lm
	SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy $(QEMU) ./aarch64/test_sdl2_frontend
