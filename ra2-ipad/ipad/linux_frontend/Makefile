CC       ?= cc
AR       ?= ar
CFLAGS   ?= -std=c11 -Wall -Wextra -Werror -O2 -g
SDL2_CFLAGS := $(shell sdl2-config --cflags)
SDL2_LIBS   := $(shell sdl2-config --libs)
HAL_LIB     := ../libra2_ipad_hal.a

.PHONY: all test clean

all: libra2_linux_sdl2.a

ra2_linux_sdl2.o: ra2_linux_sdl2.c ra2_linux_sdl2.h ../ra2_hal.h
	$(CC) $(CFLAGS) $(SDL2_CFLAGS) -c -o $@ $<

libra2_linux_sdl2.a: ra2_linux_sdl2.o
	$(AR) rcs $@ $^

test_sdl2_frontend: test_sdl2_frontend.c libra2_linux_sdl2.a $(HAL_LIB)
	$(CC) $(CFLAGS) $(SDL2_CFLAGS) -o $@ test_sdl2_frontend.c libra2_linux_sdl2.a $(HAL_LIB) $(SDL2_LIBS) -lpthread -lm

test: test_sdl2_frontend
	SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy ./test_sdl2_frontend

clean:
	rm -f ra2_linux_sdl2.o libra2_linux_sdl2.a test_sdl2_frontend
