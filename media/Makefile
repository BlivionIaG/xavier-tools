# SPDX-License-Identifier: Apache-2.0
CC ?= gcc
INC_MEDIA := $(shell test -d /opt/xavier-media/r36/include && echo -I/opt/xavier-media/r36/include)
CFLAGS ?= -O2 -std=gnu11 -Wall -Wextra -Werror $(INC_MEDIA)
LDFLAGS ?= -ldl -lpthread

all: xavier-nvcodec

xavier-nvcodec: xavier_nvcodec.c
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)

install: xavier-nvcodec
	install -Dm755 xavier-nvcodec $(DESTDIR)/usr/local/bin/xavier-nvcodec

clean:
	rm -f xavier-nvcodec

.PHONY: all install clean
