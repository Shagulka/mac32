# Test programs: each .c or .m file here is a small 32-bit program that calls one
# API and checks the result. Exit status 0 is a pass. They need no game files.
#   make test            (from the top folder) builds and runs them all
#   make -C tests run T=smoke           runs one
include ../guest/link32.mk
CFLAGS = -target i386-apple-macos10.9 -O1 -Wall -fno-builtin -fno-stack-protector \
         -nostdlib -Wl,-w -Wl,-undefined,dynamic_lookup $(LINK32)
ENGINE = ../Mac32.app/Contents/MacOS/mac32
T ?= $(basename $(wildcard *.c *.m))
BIN = $(T:%=build/%)

all: $(BIN)

build/%: %.c ../guest/libSystem.$(STUB) | build
	$(CC) $(CFLAGS) $< ../guest/libSystem.$(STUB) -o $@
build/%: %.m ../guest/libSystem.$(STUB) | build
	$(CC) $(CFLAGS) -fobjc-runtime=macosx-fragile-10.6 -Wno-format -Wno-objc-root-class $< ../guest/libSystem.$(STUB) -o $@

# two copies of one library, for dlclose_atexit
build/closer_%.dylib: libs/closer.c ../guest/libSystem.$(STUB) | build
	$(CC) $(CFLAGS) -dynamiclib $< ../guest/libSystem.$(STUB) -o $@
build/dlclose_atexit: build/closer_a.dylib build/closer_b.dylib

build:
	mkdir -p build

# each program's output goes to build/<name>.log
run: all
	@fail=0; for t in $(T); do \
		"$(ENGINE)" build/$$t > build/$$t.log 2>&1; s=$$?; \
		if [ $$s = 0 ]; then echo "pass  $$t"; \
		else echo "FAIL  $$t (status $$s, see tests/build/$$t.log)"; fail=1; fi; \
	done; exit $$fail

clean:
	rm -rf build

.PHONY: all run clean
