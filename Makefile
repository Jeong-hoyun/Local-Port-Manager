CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Wpedantic

.PHONY: all clean
all: port-manager

port-manager: main.c ports.c ports.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 $(LDFLAGS) -o $@ main.c ports.c $(LDLIBS)

clean:
	rm -f port-manager
