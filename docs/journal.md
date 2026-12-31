# mac32 development journal

What was learned while building mac32, by subject, including the dead ends.
Dates are 2026. For an overview, start with the [README](../README.md); open
problems are in the [issues](https://github.com/Shagulka/mac32/issues).

Ground rules: only games the player owns, nothing from Valve's code or files is
committed here, no leaked source code. mac32 never fakes Steam or patches an
ownership check, and it changes nothing in VAC.

Contents: [Timeline](#timeline) · [Rosetta](#rosetta-and-32-bit-code) ·
[Memory and threads](#memory-and-threads) · [Loader](#loader) ·
[C library](#c-library) · [C++](#c) · [Objective-C and AppKit](#objective-c-and-appkit) ·
[Windows and input](#windows-and-input) · [Graphics and text](#graphics-and-text) ·
[Sound and video](#sound-and-video) · [QuickTime 7](#quicktime-7) · [Files](#file-records) ·
[Generated bridges](#generated-bridges) · [Steam](#steam) ·
[Programs](#programs) · [Calls that fail on purpose](#calls-that-fail-on-purpose) ·
[Building](#building) · [Testing and debugging](#testing-and-debugging)

## Timeline

| Date | What |
|---|---|
| Oct 8 | The probe shows that Rosetta runs 32-bit code. The loader runs Valve's `libtier0`, then Portal 2's own code, its main menu through the Steam bridge, a chapter 9 save, and by evening sound, Bink videos and C++ exceptions. Portal 2 plays with a real mouse. |
| Oct 9 | Portal 2 no longer runs out of memory in long sessions. Half-Life reaches its maps. OpenTTD and VLC start. The `mac32` command. The license becomes GPL-3.0-or-later. |
| Oct 11 | Portal and Half-Life 2 get fonts and load maps. CoreGraphics, CoreFoundation and Carbon bridges come from the SDK headers. GCC 4 C++ streams, SDL 1.2, QuickDraw, libc++. DOSBox, ScummVM, Tux Paint and Counter-Strike 1.6 run. |
| Oct 12 | Windows of SDL 2 games reach the screen. Older Steam interfaces and the server browser. Counter-Strike 1.6 plays on VAC-secured servers. Version 0.1. |
| Oct 13 | Counter-Strike's round-end crash, the NSApp class swap, C library gaps, CI. |
| Oct 14 | MIDI music through MusicPlayer and a small QuickTime; file records. |
| Dec 26 | Builds with Xcode 27. |
| Dec 28 | MPEG Streamclip runs on Apple's own QuickTime 7. |

The changes of Oct 13 and 14 pass the self-test, but most have not been used by
a program yet: [#18](https://github.com/Shagulka/mac32/issues/18).

## Rosetta and 32-bit code

Found by trial with `tools/probe` and by `strings` on
`/Library/Apple/usr/libexec/oah/libRosettaRuntime`, on an M2 Pro with macOS
26.3.1. The probe runs a hand-written i386 function and a CRC32 built by clang.
The CRC contains the byte `48` (`dec eax`), which would be a REX prefix in
64-bit mode, so a right answer proves that the code ran in 32-bit mode.

1. `-pagezero_size 0x1000` frees the low 4 GB; `mmap` with `MAP_FIXED` works there.
2. GDT selector 0x1b (32-bit user code on an Intel Mac) is rejected:
   `rosetta error: invalid gdt selector index 3`.
3. `i386_set_ldt(LDT_AUTO_ALLOC, ...)` is rejected ("kLdtAutoAlloc not
   supported"), and so is more than one selector per call. An explicit index
   works: `i386_set_ldt(16, &desc, 1)` returns 16, selector 0x87. The descriptor
   is a flat 32-bit code segment (type 0x1a, dpl 3, D=1, G=1, limit 0xfffff).
4. `ljmpl *mem` from 64-bit code does NOT switch to 32-bit mode: the 32-bit `ret`
   popped 8 bytes. `iretq` with a frame {rip, cs=0x87, rflags, rsp, ss} DOES
   (Wine does the same, signal_x86_64.c), and so does `lretq` with {rip, cs},
   which is 3 ns faster.
5. `push $0x2b; push eip; lret` leaves 32-bit mode.
6. Loading ds/es with 0x23 in 64-bit mode is accepted. A nonzero GS is not
   ("setting GS to a nonzero selector is unsupported"), so 32-bit code cannot
   read thread data through `%gs`.
7. Pages made RWX with mprotect are fine; the trampoline writes its own data.
8. `%gs`-relative reads in 64-bit mode still work after a trip through 32-bit mode.
9. x87 st(0) carries across the switch: `fldl` in 64-bit code before `iretq`
   gives the 32-bit caller its double.
10. A host `pthread_exit` inside a 32-bit call wedges Rosetta at 100% CPU. A
    guest `pthread_exit` jumps back to `thread_main` with longjmp instead.

A call from 32-bit code to the host and back costs about 64 ns on an M1 Pro with
macOS 26.7.3 (`mac32 selftest` measures it, with a little more around it). It was
100. The two mode switches alone take 56, and nothing found makes them cheaper.
The rest was the dispatcher: a `__thread` variable is a function call (5 ns), and
so is a jump table, near enough. What is kept per thread is now read through
`%gs` (`struct hthread`). Loading ds and es costs 30 ns, so `t_call32` does it only
when they are not set yet; a call from the host to 32-bit code went from 128 to
92 ns.

So `tramp.s` answers the commonest libc calls in 32-bit code (`fast_fn` in
`cpu.c` lists them), and jumps to the host stub for what it leaves alone: copies
over 64 KB, fills over 128 KB, `tolower` above ASCII. With `-t` every call goes
to the host, so the trace is complete. Measured on the M1 Pro:

- SSE2 loops in 32-bit code are as fast as the host's libc or faster, since that
  is x86_64 code under Rosetta too. `rep movs`, `repne scasb` and byte loops are
  up to 10 times slower than the host on long buffers.
- SSE4.1 (`roundss`) works in 32-bit mode.
- An `flds` and `fstps` pair costs 36 ns, so a function that returns a float cannot
  take less than that. x87 arithmetic comes on top; compute in SSE.
- `sinf`, `cosf`, `tanf`, `asinf`, `acosf` take about 42 ns (host: 125 to 145),
  `atan2f` 44, and `__sincosf`, which returns nothing in st(0), 5 (host: 110). They
  are at most 1 ulp from macOS's libm: checked for every float up to 2^23 in size,
  and for 390 million pairs with `atan2f`. Larger arguments go to the host.
- In a `.macro` without named parameters the assembler takes `$2` in `$28` for an
  argument. Give the macro a parameter, even one it does not use.

**OpenGL command ring** (`gl_ring.c`, stubs in `tramp.s`). About 45 void OpenGL
calls are written to a 64 KB buffer in 32-bit code (10 to 20 ns each) and run
together at the thread's next host call, whatever that is. The rules that keep the
order and the data right are at the top of `gl_ring.c`. Two facts shaped it:

- 32-bit code cannot ask which thread it is on, so the stubs compare `esp` with the
  owner's stack.
- A draw call may wait only if it reads nothing but buffer objects. The stubs
  follow the bound buffers for this, per vertex array object.

The Walking Dead's menu scene makes 8,700 OpenGL calls a frame. Host calls of its
render thread went from 12,500 a frame to 3,800, and the thread's CPU time from 6.0
to 5.5 ms. The frame rate was at the 60 Hz limit before and after.

**errno.** Each thread has its own word above its guest stack, since a program may
write it through the address `__error()` gave and read it again without a call.
Once a thread has asked for it, each host call but an OpenGL one starts with that
value and leaves its own there, and a callback gets it and hands it back.

**Mutexes** (`pthread.c`, stubs in `tramp.s`). A guest mutex is a lock word in guest
memory, taken and released in 32-bit code when nobody else wants it: 13 ns for
the pair instead of 184, and 5 for a recursive mutex the thread already has. The
host sleeps and wakes with `__ulock_wait`, as libc++ does. Facts behind it:

- A recursive mutex needs to know its thread, and 32-bit code cannot ask. A table
  gives the guest's `pthread_t` for each 4 KB page of the stacks mac32 made; `esp`
  is the index. `pthread_self` uses it too. On a stack of the program's own the
  table has 0, and the host does the work.
- Nothing may touch the mutex after the store that frees it, since the next holder
  may destroy it and free the memory. Waking by address is safe then.
- An unlock goes to the host while OpenGL calls of the thread wait in the ring.
- A condition variable has a host mutex of its own around the sleep, because the
  guest mutex is no longer one that `pthread_cond_wait` could release. It counts its
  waiters in guest memory, so a signal that nobody waits for stays in 32-bit code.
- Unlike the system's mutexes, these do not lend the waiter's priority to the holder.
- `MAC32_FAST_MUTEX=0` puts a host mutex behind every guest mutex again.

The Walking Dead locks 5 million times before its menu shows: 72% recursive mutexes
(a quarter of those already held), 28% normal ones, 14 locks contended.

How the switch is built: `tramp.s` is copied to a low page. `t_call32` goes from
64 to 32 bits and nests; the saved host rsp is in a pthread TSD slot.
`t_hostcall32` goes from 32 to 64; an import stub is `push idx; jmp
t_hostcall32`, and the host function runs on the guest stack. `invoke.s` makes a
SysV call with converted arguments. Nested guest calls must place their
arguments well below the *real* rsp, not below `__builtin_frame_address`:
inlining made that gap vanish.

## Memory and threads

- The host is not position-independent, sits at 0x200000000, and has a
  `__RESERVE` zerofill segment (no access) over [0x1000, 0xf0000000). It keeps
  the low 4 GB free from exec onward. Without it the kernel puts the host's
  early mallocs in low memory before `main()`, and a later `MAP_FIXED`
  reservation wipes them (crash at 0x43000).
- The kernel maps that zerofill as 128 MB entries, so walk them all when
  checking. Host code cannot refer to a symbol in `__RESERVE` (too far for a
  32-bit offset); check it with `mach_vm_region`.
- mac32's own pages start at 0x10000000, because an old program can have a fixed
  address below that (OpenTTD: 0x1000-0xa86000). The gap goes to the allocator
  once the program is mapped.
- Portal 2 used to close by itself after a long session, with
  `fatal: out of low memory`. `low_pages` never took anything back: blocks over
  2 KB, `munmap`, aligned blocks, and the 8 MB stack of every thread that GCD
  retired. Now freed ranges go on a sorted, merged list that is used first;
  stacks go back from a pthread key destructor; sizes of 2 to 32 KB come from
  512 KB slabs; guest FILE slots (4096) are reused. The self-test churns 40 GB of
  1 MB blocks, a million mixed allocations and 2000 threads.
- Guest stacks are at least 8 MB, since host AppKit runs on them.
- `valloc` must be page-aligned (GLib aborts), and `pthread_equal` must accept 0
  ("no thread" in Firefox's NSPR).
- Suspended threads: `pthread_create_suspended_np` with `thread_resume`.

## Loader

- `macho.c` reads classic relocations, indirect symbols, 5-byte `__jump_table`
  stubs and `LC_DYLD_INFO`. It binds everything at load and runs `LC_ROUTINES`
  and `__mod_init_func`. `dlopen` and `dlsym` from the program load more images.
- A classic relocation's `r_address` counts from segment 0 (`__PAGEZERO`), not
  from `__TEXT`. External fixups landed 4 KB off and overwrote data (OpenTTD).
- Weak imports that do not exist bind to 0, as in dyld. The Source engine checks
  only some of them, so provide a whole family (`CGDisplayCopyDisplayMode`).
- Missing data imports that are host objects (`NSFontAttributeName`) are looked
  up with `dlsym`; before, the program read a code stub as a pointer.
- `dlopen` of a system path gives a "host libraries" handle, and `dlsym` on it
  uses the host table (Valve's libtogl opens libGL by path).
- Thread-local variables: `guest/tlv.s`.
- The Miles sound library uses the old dyld calls (`NSLookupAndBindSymbol` and
  others), so those are answered from the loader.

## C library

- Hand-written entries where i386 layouts differ: FILE, tm, timeval, timespec,
  `size_t *` in sysctl, pthread objects, termios, hostent, passwd, z_stream,
  varargs, scandir with guest callbacks.
- `stat` has an old 96-byte layout and a `$INODE64` one, which is 108 bytes on
  i386, not 144: writing 144 smashed the stack.
- Signals (`src/signals.c`): the host handler writes to a pipe, and a thread calls the
  program's handler, since the signal may strike in the middle of a call between the
  two worlds. `raise` and `kill` to itself run the handler at once. Before this, a
  program that caught `SIGALRM` ended when its timer went off. macOS blocks signals by
  thread and the host's threads block none, so what the main thread blocks is held back.

## C++

- Exceptions and RTTI: LLVM 17's libunwind and libc++abi built for i386
  (`guest/libmac32cxx.dylib`). libunwind finds unwind data through a host
  `_dyld_find_unwind_sections`, which the loader answers from the image's
  `__eh_frame` and `__unwind_info`. The Source engine's MP3 parser throws and
  catches in normal play, so games need this.
- `guest/rt.c` and `rtstring.c` have what old programs expect from libstdc++:
  red-black trees and GNU's copy-on-write `std::string` and `std::wstring`.
- `substr` returns its string through a hidden pointer, and on i386 the called
  function takes that pointer off the stack (`ret $4`). A C function does not, so
  every call left the caller's stack 4 bytes off. `tests/string_substr.c`
- GCC 4's iostreams (`guest/iostream.cpp`): the classes have the same bases,
  members and virtuals as in GCC 4.0/4.2's headers, so clang lays out objects,
  vtables and VTTs as GCC did. Celestia inlines the `ifstream` and
  `istringstream` constructors and needs the VTTs. static_asserts pin the i386
  sizes: ios_base 112, basic_ios 136, streambuf 32, istream 144.
- Programs that link `/usr/lib/libc++.1.dylib` get libc++ 17 as guest code
  (`libmac32cxx2.dylib`), with libc++abi's stdexcept. Its float-to-text part is
  missing: [#16](https://github.com/Shagulka/mac32/issues/16).

## Objective-C and AppKit

`objc.m` reads the old runtime's `__OBJC` data (`__module_info`,
`__message_refs`, `__cls_refs`, categories), makes a real host subclass for each
guest class, with methods installed as `_objc_msgForward`, and forwards guest
messages to host objects with NSInvocation.

i386 rules: CGFloat is a float, so NSRect, NSPoint and NSSize are float structs;
NSInteger is an int, BOOL a char. NSRect returns through `objc_msgSend_stret`
(the callee pops), floats through `objc_msgSend_fpret` (st0), NSPoint and NSSize
in edx:eax.

- Never wrap forwarded messages in `@autoreleasepool`: returned objects belong
  to the program's own pools.
- Keep the NSInvocation alive across `-invoke`: the message may release the pool
  that owns it.
- Pointer arguments such as `^{CGImage=}` carry handles: unwrap any pointer that
  is a known handle.
- Type strings: keep struct names (an `l`->`i` pass turned `SDL_Window` into
  `SDI_Window`); pointers to structs become `^v`; NSRange widens to `QQ`.
- The runtime calls `.cxx_destruct` with no selector argument. As a forwarding
  stub it read a stale register as the selector: Half-Life's random
  "-[SDLTranslatorResponder <garbage>]: unrecognized selector". It and
  `.cxx_construct` now have real IMPs.
- `performSelector:withObject:` with a method that takes a number: SDL 2 sets a
  window's style so. The word is passed as the method declares it, not as an object.
  `tests/perform_selector_number.c`
- Valve's i386 SDL2 declares properties with no accessors and no ivars
  (`SDL_VideoData`, `SDL_WindowData`); mac32 keeps them as associated objects.
- System class handles carry an i386 class layout, because `[super x]` in a
  category's class method reads the class's isa (VLC's AppleRemote.m).
- Categories can come before the module that has their class (Celestia).
- `class_getInstanceMethod` can send a class `+initialize`, which is guest code.
  While an image loads, read the method lists instead (Firefox, Adium).
- Nib outlets: AppKit calls `set<Outlet>:` if the object answers it, else writes
  a host ivar, and never uses KVC. Each guest object ivar without a setter gets
  one. Host classes are made at load, so nibs can create them.
- `dlclose` unloads nothing. What a library left with `atexit` is dropped at the end
  if the program had closed that library: by then the libraries it uses may be gone.
- A main thread that waits on a condition does the window work of other threads
  meanwhile (`main_sleep` in `pthread.c`), or Portal 2's drawing thread, which sets up
  the window while the main one waits for it, would hang.
- Portal 2's main thread fills buffers and textures while the other one draws, and
  libtogl has no lock for that. `patches/portal2_drawing_thread.c` puts one around the
  functions that use the device: tickets, in 32-bit code, so a free lock costs no host
  call. Standing still in `sp_a1_intro3` the thread gave 174 to 180 frames a
  second, against 133 to 142 without it (before the lock).
- A worker thread's screen calls go to the main thread. If the main thread waits
  for an NSLock that worker holds, neither can go on, so it runs those calls
  while it waits. Other kinds of lock still block it.
- Old nibs can hold a number as a table column's identifier. AppKit compares it
  as a string when it converts a combo box, so mac32 makes it one first
  (MPEG Streamclip).
- `+poseAsClass:` onto NSApplication is remembered for NSApplicationMain.
- Converted by hand: `stringWithFormat:`, `countByEnumeratingWithState:`,
  `getRectsBeingDrawn:count:`, NSTrackingRectTag, and `getBitmapDataPlanes:`,
  whose planes are now in guest memory.

## Windows and input

- **Windows that never showed (Oct 12).** AppKit said Counter-Strike's window was
  visible, but the window server had it off screen. The Carbon calls
  `TransformProcessType` and `SetFrontProcess`, made before NSApp exists, leave a
  process unable to show windows. mac32 now makes NSApp with a regular
  activation policy just before the program runs, and answers those calls
  through AppKit.
- **NSApp's class.** NSApp then has to take the program's own NSApplication
  subclass (`NSValveApplication`; without it Portal 2 needed double clicks). The
  swap happens on `+sharedApplication`, and also when an image registers a
  subclass that nobody sent it to, as Valve's launcher and shader libraries do.
  It needs equal instance sizes and the main thread, and a later
  `+sharedApplication` replaces a guess. `MAC32_NSAPP_GUESS=0` turns guessing off.
- **Clicks.** Valve's launcher reads `GetCurrentEventButtonState()` and
  `[NSEvent mouseLocation]`; mac32 answers from `NSApp.currentEvent` and
  `pressedMouseButtons`. SDL reads the real mouse, so clicks sent by automation
  tools do not register.
- **SDL 1.2 (Quartz)** draws each frame into
  `[NSGraphicsContext graphicsContextWithWindow:]`, which now returns nil. mac32
  hands back a stand-in tied to the window; an image drawn into it becomes the
  contents of a layer. SDL also needs private CPS calls, `CGPalette*`,
  `CGDisplayBaseAddress`, a real run-loop source from
  `IORegisterForSystemPower` (SDL releases it even on failure), `FSGetVolumeInfo`
  (no CDs), and 0 from `GetScriptManagerVariable`, so SDL keeps its own key map.
- **SDL 1.2.13** (ScummVM, Tux Paint) draws through QuickDraw: `quickdraw.m`
  gives it an NSQuickDrawView whose port is a PixMap in guest memory, shown on
  `QDFlushPortBuffer`.

## Graphics and text

- OpenGL functions come from the SDK headers (`tools/gen_gl.py`) and are found
  with dlsym. Pointer arrays, `glGetString` and mapped buffers are by hand: a
  mapped buffer is a low copy, one per buffer name, pushed back on flush or
  unmap and freed with the buffer.
- A background thread that draws in AppKit moves to the main thread with its GL
  context. GL calls with no current context use the last one the program made
  current (Celestia).
- CGBitmapContext pixels are always in guest memory.
- ATSUI on CoreText: text color is tag 288 (`kATSURGBAlphaColorTag`, 4 floats),
  `ATSLayoutRecord` is packed to 14 bytes, and `kATSUFromTextBeginning` and
  `kATSUToTextEnd` are special values.
- Valve's Nov 2024 Mac build of Portal and Half-Life 2 has no font code:
  `CFontManager::CreateOrFindWin32Font` stores a NULL font, and the leftover
  `COSXFont` does not fit the interface its callers use. `srcfont.m` is a
  CoreText font with the layout read from those callers. It registers the game's
  `resource/*.ttf` files, which the Mac build skips, and matches names strictly
  (family, full or PostScript).

Open: portals ([#5](https://github.com/Shagulka/mac32/issues/5)), Counter-Strike's
menu tiles ([#6](https://github.com/Shagulka/mac32/issues/6)).

## Sound and video

- AudioQueue (Source engine): each buffer has a 28-byte i386 twin with its own
  sample memory, copied to the host buffer on enqueue.
- AudioUnit output: `AudioBufferList` entries are 12 bytes on i386, 16 on x86_64.
  The old names ('aunt'/'out ') and the version 1 input callback work too.
  AUGraph is there for DOSBox's MIDI synth.
- Sound Manager channels play through AudioQueue (`sndmgr.c`). Bink gives 16-bit
  samples in native order, so the order is picked by how smooth the wave is.
- Bink videos need the Time Manager: `TMTask` is 2-byte packed with `tmAddr` at 6.
- Source pauses its sound while its window is not the active app, so a test run
  in the background is silent.
- With AudioUnits bridged, the Source engine tried to record voice. Sound input
  is refused, so it turns voice off and macOS shows no microphone prompt;
  AudioConverter has only its simple calls:
  [#12](https://github.com/Shagulka/mac32/issues/12).

**MIDI music.** 64-bit macOS has no QuickTime, and a missing call stops a program.
OpenTTD 1.1.5 has two music drivers:

- `cocoa_m` uses AudioToolbox's MusicPlayer, which macOS still has.
  `MusicSequenceLoadSMFWithFlags` turns its `FSRef` into a path;
  `MusicTrackGetProperty` converts the loop record (12 bytes on i386, 16 on
  x86_64).
- `qtmidi` uses the QuickTime Movie Toolbox. `quicktime.m` has a small one: it
  accepts a file only if it starts with `MThd` (OpenTTD's songs end in `.gm`) and
  answers `noMovieFound` for the rest. A `Movie` is a token for a MusicSequence
  and MusicPlayer, at 600 units per second. `GetMovieTime` returns exactly the
  duration once the song is done. Volume is set on the graph's output unit
  again after each preroll, since the units exist only once the graph is open.
  `Gestalt('qtim')` returns 0x07608000.

The host side has played a one-second MIDI file. OpenTTD's build comes without
songs (`no_music.obm`), so a real test needs a music set. QuickTime video:
[#10](https://github.com/Shagulka/mac32/issues/10).

## QuickTime 7

`MAC32_QUICKTIME` names a folder with Apple's 32-bit QuickTime 7.6.4. mac32 loads
its libraries as guest code, and the `tb*` files and `toolbox.c` supply the Mac
Toolbox under it. Those entries replace mac32's own small QuickTime, and only
when the variable is set.

- **Components.** They come from the `thng` and `thga` resources of each
  `.component`. `GetComponentInfo` must return the component's own ID in the
  flags mask field, since QuickTime uses it to tell a component from an open
  instance.
- **Search order.** `QuickTimeMPEG` goes first. `QuickTimeComponents` has a
  sound-only alias of the MPEG importer, and a program that asks for the importer
  by type alone got that one: sound, no picture.
- **Lookups.** The codecs look up a long list of old Carbon calls and quit if one is
  absent, though they use few. `dlsym` gives them a stub that logs the name if
  it is called. `dlsym` must also clear the last error first, or a good result
  looks like a failure.
- **Sound converter.** In a packed format one frame is one packet. When the input
  callback returns false it has no data for now, which is not the end of the
  stream. Only `SoundConverterEndConversion` flushes.
- **AudioFormat.** Five of its queries (matrix mix map, channel map, layout compare,
  balance fade, panning matrix) carry pointers in the specifier. Left as 32-bit,
  they made all sound silent, with no error.
- **Aliases.** An alias to a file that does not exist yet returns `fnfErr` (-43) but
  still fills in the alias or the `FSSpec`. Export and Save As depend on that.
- **Garbage collection.** QuickTime reads `kCFUseCollectableAllocator`. With no such
  value it read a stub's code, took it for "on", and gave its classes' finalize
  functions to the collector. No frame's buffer was freed, so an export ran out
  of 32-bit memory in seconds. The value is 0, like the other data in `tbmisc.m`.
- **Decoder records.** The H.264 decoder opens again for almost every frame. It
  gets its record from `vm_allocate` and frees it with `mach_vm_deallocate`, so
  that call must free.
- **Not faults.** QuickTime does not export a muxed MPEG-1 file as WAVE (-2004). It
  refuses MPEG-1 files with mono sound over 192 kbit/s (-2048), which the MPEG-1
  standard does not allow; ffmpeg's default for mono is 384. It has no MPEG-2
  decoder (-2048).

`mac32 check` reads only the program's own imports, so it does not show what
QuickTime needs. `MAC32_MISSING=log` does.

A ten-minute 640x480 H.264 export keeps all 15,000 frames, and memory holds near
1,065 MB. `MAC32_MEMSTATS=10` shows it.

`DrawText` works in a small test program; MPEG Streamclip has not used it yet. No
other program has run with QuickTime 7.

## File records

- A 64-bit `FSGetCatalogInfo` does not fill an `FSSpec`, so mac32 keeps a table of
  directories and writes the 70-byte i386 record itself: `vRefNum` is a fixed
  token, `parID` an index into the table, the name a Pascal string in MacRoman
  (an error over 63 bytes). `mac32_fsspec_path` turns it back into a path.
- `FSCatalogInfo` packs to 2 bytes on both sides and the first 56 bytes match. The
  permissions are four `UInt32` on i386 and 20 bytes on x86_64, so `finderInfo`
  is at 72 on i386 and 76 on x86_64, and what follows moves by 4.
- `FSSetCatalogInfo` returns `noErr` and writes nothing: `qtmidi` sets a file type
  with it and takes an error as a failed song, and mac32 does not change the
  user's files for that.
- `FSCreateDirectoryUnicode` returns `paramErr` when the caller asks for catalog
  info.

## Generated bridges

`tools/gen_api.py` reads the SDK headers and writes the CoreGraphics,
CoreFoundation and Carbon entries; hand-written ones win. The type codes are in
its header and in `thunks.c`. Two results are easy to get wrong: CGPoint and CGSize
come back in two SSE registers on the host and in eax:edx on i386; CGRect and
CGAffineTransform come back in memory, where the hidden pointer is the first
guest argument and the callee pops it.

For Carbon it takes only the names in `tools/wanted.txt` (from
`tools/wanted.sh`), plus `tools/carbon_protos.h` for declarations the SDK dropped,
and removes entries the 64-bit SDK rejects. Known mistakes:
[#19](https://github.com/Shagulka/mac32/issues/19).

## Steam

Mac Steam has only a 64-bit client library, which the game's 32-bit
`libsteam_api` cannot load. mac32 stands between them, and Steam does every check
itself.

- `libsteam_api` finds Steam over Mach IPC, which passes straight through: port
  names and message headers are 32-bit everywhere. It then opens
  `steamclient.dylib`; mac32 answers with entries that call the real one.
- Each interface is a guest block whose vtable is host stubs. A stub takes the
  matching slot of the host's vtable, converts the arguments, and wraps returned
  interfaces by the version string.
- Method signatures come from `steam_api.json` (`third_party/`). It leaves out
  Steam's private slots (`ISteamClient::RunFrame`,
  `ISteamUtils::GetCSERIPPort`, `ISteamGameServer::InitGameServer` and others), so
  slots are read from the game's own flat functions
  (`mov (this),vt; jmp *off(vt)`), and only when its library has the accessor for
  that exact version.
- Callback data is packed to 4 bytes on macOS, the same in 32 and 64 bits. Only
  `CallbackMsg_t`, which has a pointer, is converted.
- Handles such as `HServerListRequest` (`void *`) are mapped.
- A game needs `SteamAppId`, as Steam sets it; `mac32 run` does this.

**Old accessors.** Half-Life's `libsteam_api` is from 2026 and no longer exports the
unversioned `SteamApps()` style functions its engine imports, so it could not
load on a real 32-bit Mac either. mac32 supplies them, from the versioned ones
(`SteamAPI_SteamApps_v008()`) or `SteamInternal_FindOrCreateUserInterface`. They
must return the version the caller was built for, because Valve reordered some interfaces:

- `SteamGameServer()` gives 012. In 014, slot 38 is
  `SendUserConnectAndAuthenticate`, where the engine expects
  `GetNextOutgoingPacket`.
- `SteamFriends()` gives 014. 017 puts `GetFriendSteamLevel` and five friend-group
  calls before `HasFriend`, so later slots are six off. Counter-Strike 1.6 called
  slot 28 for an avatar (`GetSmallFriendAvatar`), got `ActivateGameOverlay`,
  used its empty result as an image, and crashed in the scoreboard when a round
  ended. The order of 014 comes from
  `CAdapterSteamFriends014` in the host's steamclient.
- `SteamClient017` has its own layout, and `SteamClient021` borrows the names of
  020 with slots read from the game's library. Other interfaces older than mac32's tables
  use the start of the next newer one, since they only gained methods.

`ISteamRemoteStorage` 012 is 016 without the three asynchronous methods that come
third to fifth there. With the table of 016 a game can write saves and not list them.

**Server browser.** Steam gets host stand-ins for the game's response objects.
`gameserveritem_t` is converted (`m_steamID` at 364 on i386, 368 on x86_64).

Not bridged: [#17](https://github.com/Shagulka/mac32/issues/17).

## Programs

The README lists what runs. Here is what is particular to each.

- **Portal 2** (app 620): `portal2_osx` and 46 libraries in `bin/osx32`, i386
  only, importing about 1,900 symbols from 27 system libraries. Built against
  Steamworks SDK 1.55 or so. Its Chromium library is skipped:
  [#14](https://github.com/Shagulka/mac32/issues/14).
- **Portal, Half-Life 2** (Nov 25 2024): SDK 1.65 and the font patch above.
- **Half-Life, Counter-Strike 1.6**: one folder, SDL 2 with ARC and blocks. Their
  patches are in the README.
- **Counter-Strike: Source** (last Mac build) has no `hl2_osx`; Half-Life 2's works,
  since it loads `bin/launcher.dylib` from the current folder, and `MAC32_EXE_AS`
  tells the game its own folder. The launcher makes a window only with `-vulkan`,
  which asks for a library that is not there: patched. The game still cannot run
  on any Mac as downloaded. Its client and server were built against an older
  `tier0` than `bin/` has: `ThreadInterlocked*` exports are missing and
  `ICommandLine::ParmValue` is in other vtable slots.
- **OpenTTD 1.1.5**: a 10.4 program at a fixed address. Runs from its own folder
  with OpenGFX in `data/`.
- **MPEG Streamclip 1.9.3 beta 8**: needs QuickTime 7 (above). Its "High Level" audio
  mode doubles the volume of MP2 sound on the way in, and it writes MP2 at half
  volume. That is the program's choice.
- **VLC 1.1.12**: [#8](https://github.com/Shagulka/mac32/issues/8).
- **Celestia 1.6.1**: runs. AppKit took the program's own path, an argument of
  mac32, for a document and asked Celestia to open it; that was the error of
  [#7](https://github.com/Shagulka/mac32/issues/7). mac32 now hides its own arguments.
- **Firefox 3.6.28**: [#9](https://github.com/Shagulka/mac32/issues/9).
- **Transmission 1.93** has a 64-bit slice, so it does not need mac32.

## Calls that fail on purpose

Where an API cannot work or is not bridged, mac32 fails the way the API itself
does, and the program carries on:

- Chromium (`cef_initialize` and others): reports that it did not start. mac32's
  entry wins over the game's own export ("!name").
- curl: options that take a pointer to anything but a known string, and `curl_multi`:
  [#15](https://github.com/Shagulka/mac32/issues/15)
- Game controllers and force feedback: none
  ([#11](https://github.com/Shagulka/mac32/issues/11))
- Sound input, `AudioUnitRender`
- Handlers for crashes (`SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGFPE`, `SIGTRAP`): kept, not
  called, since mac32 writes its crash report
- QuickTime other than MIDI, without Apple's QuickTime 7: image codecs (ScummVM),
  the Tune Toolbox and Note Allocator (SDL_mixer), recording and GWorlds (Valve's `video_quicktime.dylib`)
- `KeyTranslate`: 0

## Building

- The linker of Xcode 27 has no i386. `tools/get-ld64.sh` builds Apple's older
  ld64, and `guest/link32.mk` uses it when Xcode's own cannot do the job. A check
  for i386 has to link with a libSystem, or every linker refuses.
- With an older Xcode on a newer macOS, set both `DEVELOPER_DIR` and `SDKROOT`:
  its linker cannot read the newer SDK.

## Testing and debugging

- `lldb --batch -o 'run ...'` works under Rosetta and gives the fault address.
  macOS has no `timeout` command.
- A crash report prints the last 32 host calls of the thread and the guest's
  call chain with symbol names. It runs on an alternate stack.
- `MAC32_TRACE=a,b` limits `-t` to matching calls and selectors.
- Long tests of a Source game: start it with `-usercon +ip 127.0.0.1
  +rcon_password ...` and send `map` over RCON. `wait` on the command line does not
  advance. `+volume 0` loses to the saved setting, so mute over RCON as well.
  Loading a map can delete the `.HL1` to `.HL3` files in the save folder.
- Portal opens its command port in single player only after `net_start` in
  `autoexec.cfg`. `+maxplayers 2` opens it too, but asks for a Steam game server.
- Some screenshot tools capture windows that are not on screen, so a picture
  does not prove that a window shows. Ask the window server for its on-screen
  list.
- Frame rates measured in the background are throttled (about 15 fps).
