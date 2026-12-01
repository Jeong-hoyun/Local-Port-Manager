CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Wpedantic
APP := Local\ Port\ Manager.app
APP_EXECUTABLE := $(APP)/Contents/MacOS/LocalPortManager
APP_PLIST := $(APP)/Contents/Info.plist

.PHONY: all app test clean
all: port-manager app
app: $(APP_EXECUTABLE) $(APP_PLIST)
	@if ! codesign --verify "Local Port Manager.app" 2>/dev/null; then \
		set -e; \
		stage=$$(mktemp -d); \
		trap 'rm -rf "$$stage"' EXIT; \
		mkdir -p "$$stage/Local Port Manager.app/Contents/MacOS"; \
		cp -X "Local Port Manager.app/Contents/Info.plist" "$$stage/Local Port Manager.app/Contents/"; \
		cp -X "Local Port Manager.app/Contents/MacOS/LocalPortManager" "$$stage/Local Port Manager.app/Contents/MacOS/"; \
		codesign --force --sign - "$$stage/Local Port Manager.app"; \
		cp -X "$$stage/Local Port Manager.app/Contents/MacOS/LocalPortManager" "Local Port Manager.app/Contents/MacOS/"; \
		cp -RX "$$stage/Local Port Manager.app/Contents/_CodeSignature" "Local Port Manager.app/Contents/"; \
	fi

port-manager: main.c ports.c ports.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 $(LDFLAGS) -o $@ main.c ports.c $(LDLIBS)

$(APP_EXECUTABLE): App.m ports.o
	mkdir -p "Local Port Manager.app/Contents/MacOS"
	$(CC) $(CPPFLAGS) $(CFLAGS) -fobjc-arc $(LDFLAGS) -framework Cocoa -o "$@" App.m ports.o $(LDLIBS)

$(APP_PLIST): Info.plist
	mkdir -p "Local Port Manager.app/Contents"
	cp "$<" "$@"

ports.o: ports.c ports.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 -c -o $@ ports.c

test: tests/port-probe
	python3 tests/integration.py ./tests/port-probe

tests/port-probe: tests/port_probe.c ports.o
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 -I. $(LDFLAGS) -o $@ tests/port_probe.c ports.o $(LDLIBS)

clean:
	rm -rf port-manager ports.o tests/port-probe "Local Port Manager.app"
