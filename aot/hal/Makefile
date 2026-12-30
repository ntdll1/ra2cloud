CC      ?= cc
AR      ?= ar
CFLAGS  := -std=c11 -Wall -Wextra -Werror -O2 -g -I. -I../runtime
LDFLAGS := -pthread -lm

HAL_SRCS := ra2_hal.c ra2_hal_video.c ra2_hal_audio.c ra2_hal_input.c
HAL_OBJS := $(HAL_SRCS:.c=.o)
LIB      := libra2_ipad_hal.a
TEST_BIN := tests/test_hal

.PHONY: all test clean bridge-check cross cross-test

all: $(LIB)

%.o: %.c ra2_hal.h ra2_hal_video.h ra2_hal_audio.h ra2_hal_input.h
	$(CC) $(CFLAGS) -c $< -o $@

$(LIB): $(HAL_OBJS)
	$(AR) rcs $@ $(HAL_OBJS)

$(TEST_BIN): tests/test_hal.c $(LIB)
	$(CC) $(CFLAGS) tests/test_hal.c $(LIB) -o $@ $(LDFLAGS)

bridge-check:
	$(CC) -std=c11 -Wall -Wextra -I../runtime -c ../runtime/ra2_bridge_client.c -o /tmp/ra2_bridge_client_check.o
	rm -f /tmp/ra2_bridge_client_check.o

test: $(TEST_BIN) bridge-check
	./$(TEST_BIN)

clean:
	rm -f $(HAL_OBJS) $(LIB) $(TEST_BIN)
	rm -rf aarch64

CROSS_CC ?= aarch64-linux-gnu-gcc
CROSS_AR ?= aarch64-linux-gnu-ar
QEMU     ?= qemu-aarch64 -L /usr/aarch64-linux-gnu

cross:
	mkdir -p aarch64
	set -e; for s in $(HAL_SRCS); do $(CROSS_CC) $(CFLAGS) -c $$s -o aarch64/$${s%.c}.o; done
	$(CROSS_AR) rcs aarch64/$(LIB) $(addprefix aarch64/,$(HAL_OBJS))

cross-test: cross
	$(CROSS_CC) $(CFLAGS) tests/test_hal.c aarch64/$(LIB) -o aarch64/test_hal $(LDFLAGS)
	$(QEMU) ./aarch64/test_hal
