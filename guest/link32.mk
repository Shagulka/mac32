# How to link 32-bit code; guest/Makefile and tests/Makefile include this.
# LINK32 holds the extra linker flags, STUB the kind of libSystem stub to link with.
CC = clang
CCTOOLS ?= $(HOME)/Developer/mac32-deps/cctools-port
LD64 = $(CCTOOLS)/cctools/ld64/src/ld/ld
LINK32 =
STUB = tbd
.DEFAULT_GOAL := all

# The linker of Xcode 27 no longer knows i386. Then Apple's older ld64 links, built
# from source by tools/get-ld64.sh. (The test links with the stub, as the real
# links do: without a libSystem every linker refuses.)
STUB32 := $(dir $(lastword $(MAKEFILE_LIST)))libSystem.tbd
ifneq ($(shell echo 'int x;' | $(CC) -target i386-apple-macos10.6 -x c - -x none $(STUB32) -dynamiclib -nostdlib -o /dev/null 2>/dev/null && echo yes),yes)
LINK32 = --ld-path=$(LD64)
STUB = dylib
endif

# That ld64 reads no .tbd files (it would take Apple's TAPI library), so it gets the
# same names in a small library. "exit-asm.o" is the name ld64 lets through for a
# library that does not link with libSystem, which this one stands in for.
%.dylib: %.tbd | $(LD64)
	grep -oE 'dyld_stub_binder|_[A-Za-z0-9_$$]+' $< | awk '{ printf ".globl \"%s\"\n\"%s\": .long 0\n", $$0, $$0 }' | \
	  $(CC) -target i386-apple-macos10.6 -x assembler -c - -o $*-exit-asm.o
	$(LD64) -arch i386 -dylib -macosx_version_min 10.6 -install_name /usr/lib/libSystem.B.dylib $*-exit-asm.o -o $@

$(LD64):
	@[ -x $@ ] || { echo "error: this Xcode cannot link 32-bit code; run tools/get-ld64.sh first" >&2; false; }
