# mac32

Run 32-bit Intel Mac apps and games on current macOS, Apple Silicon included.

macOS stopped running 32-bit apps with Catalina in 2019, and Apple Silicon Macs
never could. mac32 loads such an app into a 64-bit process, runs its code under
Rosetta 2, and passes each call it makes to the 64-bit system libraries. Think of
it as Wine for old Mac apps.

The Mac version of **Portal 2** plays start to finish: graphics, sound, Bink
videos, mouse, keyboard, saves and Steam.

![Portal 2 under mac32](docs/images/in-game-chapter9.jpg)

## What runs

| App | Runs | What works | Limits |
|---|---|---|---|
| Portal 2 (Steam) | Yes | Plays start to finish: graphics, sound, videos, saves and Steam. | Portals can draw with odd graphics. |
| Half-Life (25th anniversary build) | Yes | Menu, New Game and maps. | None known. |
| Counter-Strike 1.6 | Yes | Plays online on official VAC-secured servers and on servers you host yourself. | Some menu background tiles draw as black stripes. |
| The Walking Dead: Season 1 (Steam) and other Telltale games | Yes | Plays at 60 fps, or 120 with generated frames. Adds [Metal graphics settings](#metal-presenter-metalfx--frame-generation) to the game's menu. | Tested only by the author of this support. |
| Celestia 1.6.1 | Yes | Loads its data and draws space. | None known. |
| Portal, Half-Life 2 (Nov 2024 Mac builds) | Partly | Menus and maps. Valve's build cannot make fonts, so mac32 [patches that in memory](#game-patches). | Sound and a full playthrough not tested. |
| MPEG Streamclip 1.9.3 beta 8 | Partly | Opens, plays, trims and converts MOV, MP4, DV and MPEG-1 files. Needs [Apple's QuickTime 7](#quicktime-7). | MPEG-2 video does not play. Longest export tested: ten minutes. |
| ScummVM 1.1.1 | Partly | Runs games: Beneath a Steel Sky plays its intro. | Not tested past the intro. |
| OpenTTD 1.1.5 | Partly | Runs and draws the game. | Sound not tested; `-s null -m null` turns it off. |
| Tux Paint 0.9.21 | Partly | Starts and draws its full interface. | Not tested further. |
| DOSBox 0.74 | Partly | Starts, draws the DOS prompt and starts its sound. | Keyboard not tested. |
| VLC 1.1.12 | No | Loads all 268 plugins and shows its main window. | Cannot open files yet. |
| Half-Life 2, Portal (Nov 25 2024 Mac builds), Portal 2 (last Mac build) | `libvstdlib.dylib`, SHA-256 `0305b99d8d3c…` and `23197c1814e2…` | A worker thread waits for its three sources of work one after the other, up to 100 ms, and several jobs in a row wake one worker. | A worker sleeps until any job is added, and each job wakes one. From [32Silicon](https://github.com/JacksonDam/32Silicon) by Jackson Dam. |
| Counter-Strike: Source (last Mac build) | No | Gets as far as starting the game code. | Valve's last Mac download mixes game code built for an older engine library (`tier0`) with a newer one, so it cannot run on any Mac as downloaded. |
| Firefox 3.6.28 | No | Starts. | Stops at the first old Carbon call mac32 does not have. |

Support for more apps is on the way. To see whether an app will run, use
`mac32 check`: it lists the system calls the app needs that mac32 does not
support yet.

### Downstream projects

- [DiRT 3 Launcher for Apple Silicon](https://github.com/PipeKnight/dirt3-apple-silicon-launcher) packages a patched mac32 runtime for Feral Interactive’s 32-bit Mac port of DiRT 3 Complete Edition. It requires the user’s installed Steam or standalone Mac copy. The launcher applies game-specific patches.

<p>
<img src="docs/images/hl2-trainstation.jpg" width="49%" alt="Half-Life 2 under mac32">
<img src="docs/images/cs16-dust2.jpg" width="49%" alt="Counter-Strike 1.6 under mac32">
</p>

## Download

Get `Mac32.app` from the [releases page](https://github.com/Shagulka/mac32/releases),
unzip it and move it to Applications. It is not notarized, so the first time,
right-click it and choose Open. You need an Apple Silicon Mac with Rosetta 2, or
an Intel Mac.

The `nightly` release there holds the newest changes. It is built each night and gets
only the self-test, so use the numbered release if you want the safer one.

## Build from source

You need the Xcode command line tools.

```bash
git clone https://github.com/Shagulka/mac32.git
cd mac32
tools/get-llvm.sh     # LLVM's libunwind and libc++abi sources, about 45 MB
tools/get-ld64.sh     # Apple's older linker, for an Xcode that cannot link 32-bit code
make
make install          # optional: links the mac32 command into ~/.local/bin
```

`make` builds the `mac32` engine, the 32-bit runtime libraries in `guest/`, and
`Mac32.app`, a bundle so macOS treats each program as a normal app. Check it with
`mac32 selftest`.

GitHub Actions also builds mac32 and runs the self-test on every push to
`master` and every pull request (`.github/workflows/ci.yml`).

`make dist VERSION=x.y` packages a release zip in `dist/`. Pushing a tag such as
`v0.2` makes GitHub Actions build, test and publish release 0.2
(`.github/workflows/release.yml`).

## Use it

**From Finder.** Open `Mac32.app` and pick a 32-bit app, drop an app on its
icon, or right-click an app and choose Open With > mac32.

**From the terminal:**

```bash
mac32 run ~/Games/OpenTTD.app
mac32 run "Portal 2"            # a Steam game, by its folder name
```

| Command | What it does |
|---|---|
| `mac32 run <app> [args]` | Run an app bundle, a program file, or a Steam game by its folder name. Also `mac32 <app>`. |
| `mac32 check <app>` | Is it 32-bit? Which of its imports does mac32 not cover yet? |
| `mac32 scan [folders]` | Find 32-bit apps in Applications, Downloads, Desktop and your Steam library. |
| `mac32 config <app> set args=... / cwd=... / env=NAME=VALUE` | Settings kept for that app, like `winecfg`. `unset env` clears all its env lines. |
| `mac32 wrap <app>` | Make a launcher in `~/Applications/mac32` with the app's name and icon, for the Dock or Launchpad. |
| `mac32 logs [app \| path]` | Follow a program's log (`~/Library/Logs/mac32-<name>.log`). Takes an app's name or its path. |
| `mac32 selftest` | Check mac32 itself. |

For a Steam game, Steam must be running and logged in. Steam checks that you own
the game; mac32 does not touch that check. `MOD=<folder>` picks the game folder
when a Source game holds more than one. Half-Life's GoldSrc games share one
folder and have no `gameinfo.txt`, so mac32 cannot tell them apart: Counter-Strike
needs `MOD=cstrike`, and without it `hl_osx` runs Half-Life.

### QuickTime 7

macOS has no 32-bit QuickTime, so a program that plays or converts video needs
Apple's own. mac32 does not include it, but can run QuickTime 7.6.4 for Leopard
from a folder. Nothing is installed in macOS.

Get `QuickTime764_Leopard.dmg` from Apple, then unpack it:

```bash
mkdir -p ~/QuickTime7 /tmp/qt7
hdiutil attach -readonly -nobrowse -mountpoint /tmp/qt7 QuickTime764_Leopard.dmg
find /tmp/qt7 -name Archive.pax.gz -exec tar -xzf {} -C ~/QuickTime7 \;
hdiutil detach /tmp/qt7
```

Tell mac32 where it is, once for each app that needs it:

```bash
mac32 config "MPEG Streamclip.app" set env=MAC32_QUICKTIME=$HOME/QuickTime7
mac32 run "MPEG Streamclip.app"
```

QuickTime 7 cannot play MPEG-2 video by itself. Apple sold that decoder
separately, and mac32 has not been tried with it.

## How it works

- **32-bit code in a 64-bit process.** Rosetta 2 still runs 32-bit x86 code if
  the process sets up a 32-bit code segment. mac32 adds one to the process's
  local descriptor table and switches with `iretq` (in) and a far return (out).
- **Low memory.** The program must live below 4 GB. The mac32 binary reserves
  that range when it is linked and hands out pages and heap blocks from it,
  reusing freed ranges.
- **Loader.** Reads i386 Mach-O files: segments, rebases, binds (classic and
  `LC_DYLD_INFO`), lazy symbols, initializers, `LC_MAIN` and `LC_UNIXTHREAD`.
- **Bridges.** Each imported function becomes a small 32-bit stub that switches
  to 64-bit code. The host side reads the 32-bit arguments, converts them
  (`long` and pointers are 4 bytes, `CGFloat` is a float, structs differ), calls
  the real 64-bit function and converts the result back. Over 3,300 functions
  are covered: libc, pthreads, CoreFoundation, CoreGraphics, Carbon, IOKit,
  OpenGL, OpenAL, AudioQueue, AudioUnit, Sound Manager, QuickTime MIDI music, zlib and more. Much of
  CoreGraphics, CoreFoundation and Carbon is generated from the SDK headers by
  `tools/gen_api.py`. A call costs about 65 ns.
- **Objective-C.** The old i386 runtime differs from the 64-bit one. Classes the
  program defines become real 64-bit subclasses whose methods call back into
  32-bit code; messages to system objects go through `NSInvocation` with their
  types converted. ARC calls, blocks, categories and `@try`/`@throw` are bridged.
- **C++.** A 32-bit build of LLVM's libunwind and libc++abi gives programs
  exceptions and RTTI. The old GNU `std::string` and iostreams are rewritten to
  match GCC 4's memory layout, since old programs build parts of them inline.
- **QuickTime.** Apple's 32-bit QuickTime 7 runs as part of the program. mac32
  supplies the old Mac Toolbox under it: components, resources, files, QuickDraw
  and the sound converter.
- **Steam.** The game's own 32-bit `libsteam_api` talks to the running 64-bit
  Steam client through mac32, which stands in for each interface. Method slots
  are measured from the game's library when it loads.

For the full story of how each part was built, see the
[development journal](docs/journal.md).

## Metal Presenter, MetalFX & Frame Generation

For 32-bit OpenGL games on Apple Silicon and modern macOS, `src/metal_present.m` provides a zero-copy `IOSurface` → Metal presentation pipeline:

- **MetalFX Spatial Upscaler** (`MAC32_METAL_UPSCALE=0|1|2|3`): `OFF`, `1.5X Balanced` (`1`), `1.25X Performance` (`2`, with 1x UI blit & CAS), and `2X Native` (`3`).
- **Metal Optical-Flow 2x Frame Generation** (`MAC32_METAL_FG=0|1|2`): `OFF`, `2X Fast` (`1`, single-direction 3-level pyramid), and `2X Quality` (`2`, bidirectional forward-backward occlusion-aware synthesis fused directly into the present shader). Runs on an async dual-queue `MTLEvent` pipeline paced for 120 Hz ProMotion.
- **Metal FXAA & 3D-Only Split** (`MAC32_METAL_AA=1`, `MAC32_UI_SPLIT=1`, `MAC32_RENDER_SCALE=35..100`): applies anti-aliasing, upscaling, and frame generation to the 3D world and leaves the UI and subtitles out of it.
- **Borderless Native Fullscreen** (`MAC32_FULL_SCREEN=0|1|2`): replaces deprecated legacy `NSOpenGLContext -setFullScreen` / `CGDisplaySwitchToMode` with a borderless Retina fullscreen window supporting 16:9 (`0`), Full Mac Screen (`1`), and No-Notch (`2`).
- **Precision FPS Limiter & 4-Line Telemetry HUD** (`MAC32_FPS_LIMIT=<N>`, `MAC32_HUD=1`): live FPS/frametime, resolution & active Metal modes, system CPU %, Apple Silicon GPU %, RAM (total + app), and Battery %, live Watts (`-XX.XW`/`+XX.XW`), and remaining time.
- **Hotkeys** (Telltale games: `F6`–`F9` or `Ctrl+Opt+U/G/F/H`; other games with `MAC32_METAL=1`: `Ctrl+Opt+U/G/F/H` only so `F6`–`F9` quicksave/quickload stay untouched): cycle MetalFX (`F6`/`U`), cycle Frame Gen (`F7`/`G`), cycle FPS limit (`F8`/`F`), toggle HUD (`F9`/`H`). In Telltale games `Cmd+Q` quits at once, even where the game ignores it, and in those built on SDL 2 `Cmd+F` switches between full screen and a window.
- **Modern macOS Input Fixes**: local physical key-state tracking for `CGEventSourceKeyState` (works without Input Monitoring TCC on macOS 15+) and physical ANSI keyCode fallback so `WASD` and action keys work on non-Latin (e.g. Cyrillic) keyboard layouts.

## Game patches

Some old Mac builds have bugs that would stop them on any Mac. mac32 fixes those
in memory when the library loads; the files on disk never change. Each patch
lives in `patches/`, and either targets an exact build (SHA-256 of its i386
code) or dynamically fingerprints an engine family. `MAC32_NOPATCH=1` turns them
all off.

| Game | Library and build | What is wrong | What the patch does |
|---|---|---|---|
| Telltale Tool Engine (The Walking Dead S1/S2, The Wolf Among Us, Tales from the Borderlands, etc.) | Universal (`patches/telltale_engine.c`, dynamic symbol & call-site scan) | Legacy Mac builds suffer from broken `hlsl2glsl` PCF shadows (`vec4(step(..., Depths.x))`), 512x512 shadow maps, heavy unbatched foliage draw calls, 20s startup hangs on dead `ping telltalegames.com`, and no Retina/MetalFX/FG controls. | Dynamically upgrades shadow maps (512→1024, override via `MAC32_SHADOW_SIZE`), fixes PCF GLSL shaders, batches micro-draws (`MAC32_BATCH=1`), hooks 3D-only render scale & UI split, injects 8 Metal/FPS/HUD controls into in-game Graphics Settings, and skips legal/logo intros (`MAC32_SKIP_INTRO=0` to restore). |
| Half-Life (25th anniversary build) | `valve/dlls/hl.dylib`, SHA-256 `dc1fa6aeb339…`, and `valve/cl_dlls/client.dylib`, SHA-256 `ad30fb6a7eff…` | The libraries mix code compiled with two layouts of the same classes, so parts of the game call the wrong function on each other's objects and maps crash. | Gives every class the newer layout. From [Valve32](https://github.com/vakesz/Valve32-MacOS) by Gabor Pinkova. |
| Half-Life (25th anniversary build) | `hw.dylib`, SHA-256 `df2a9e439cd6…` | A sentence made of streamed sounds leaves its last file open. The next word is read from that file, into a shared block that is too small, and the engine crashes. | Closes the file and makes the block large enough for every channel. From [Valve32](https://github.com/vakesz/Valve32-MacOS) by Gabor Pinkova. |
| Half-Life, Counter-Strike 1.6 (25th anniversary build) | `hw.dylib`, as above, and `valve/cl_dlls/gameui.dylib`, SHA-256 `c0366f1be3ee…` | The background layouts say `fit`, but the code only knows `scaled`, so the tiles of the menu and loading screens leave black gaps. | Treats both words the same. From [Valve32](https://github.com/vakesz/Valve32-MacOS) by Gabor Pinkova. |
| Portal 2 (last Mac build) | `bin/osx32/materialsystem.dylib`, SHA-256 `04a4f0433979…`, and `libtogl.dylib` beside it, SHA-256 `4a2dce67e619…` | The code for a drawing thread is there, but the Mac build never allows it: its stand-in for Direct3D cannot take calls from two threads. | Allows it, and lets one thread at a time use the graphics device. `mat_queue_mode 0` in the console turns the thread off. From [Valve32](https://github.com/vakesz/Valve32-MacOS) by Gabor Pinkova; the need for turns, and which calls take them, from [32Silicon](https://github.com/JacksonDam/32Silicon) by Jackson Dam. |
| Half-Life 2, Portal (Nov 25 2024 Mac builds) | `bin/vguimatsurface.dylib`, SHA-256 `6d5d9660de74…` | Font creation was compiled out: `CFontManager::CreateOrFindWin32Font` stores a NULL font and the next lookup crashes. The leftover `COSXFont` class does not match the font interface the rest of the library uses, so no font could ever be made. | Replaces that function with one that makes mac32's own fonts, drawn with CoreText (`src/srcfont.m`), and registers the game's own `.ttf` files. |
| Counter-Strike: Source (last Mac build) | `bin/launcher.dylib`, SHA-256 `7e48beb8d372…` | `CSDLMgr::CreateHiddenGameWindow` creates the game window only with `-vulkan`, and `-vulkan` needs `shaderapivk`, which the Mac build does not ship. Without it the game stops with "Failed to create SDL window". | Makes it create the window in OpenGL mode too, with the OpenGL flag (two bytes). |

## Troubleshooting

`mac32 run -v` writes a detailed log. If an app calls a system function mac32
does not support yet, mac32 stops and logs the function's name with a stack
trace. A call from inside Apple's QuickTime is the exception: mac32 logs the name
once, answers 0 and goes on.

| Setting | Effect |
|---|---|
| `mac32 run --trace name,... <app>` | Log calls and messages whose names contain these (`MAC32_TRACE` with the engine's `-t`) |
| `MAC32_MEMSTATS=30` | Log 32-bit address space use every 30 seconds |
| `MAC32_JOINLOG=1` | Log thread joins and where a stuck thread waits |
| `MAC32_HEAPCHECK=1` | Poison freed blocks to catch writes after free |
| `MAC32_NSAPP_GUESS=0` | Do not switch NSApp to an NSApplication subclass just because a library defines one (use when a game's window events act oddly) |
| `MAC32_GL_RING=0` | Send every OpenGL call to the host by itself instead of in batches (to tell a batching bug from another) |
| `MAC32_GL_METAL=1` | Translate Telltale OpenGL 2.1 commands directly to Metal without Apple GLEngine |
| `MAC32_UI_FULLRES=1` | Telltale games on a Retina screen: draw the menus and subtitles at full resolution, not half, with the 3D-only split |
| `MAC32_PROF=1` | Log how long the steps of a frame take, and each slow frame (Metal presenter) |
| `MAC32_FAST_MUTEX=0` | Use a host mutex for every guest mutex instead of 32-bit code (to tell a locking bug from another) |
| `MAC32_QUICKTIME=folder` | Use Apple's [QuickTime 7](#quicktime-7) from this folder, the one that holds its `System/Library` |
| `MAC32_MISSING=log` | Log each unsupported function once, answer 0 and go on, to list what a program needs. The program may then misbehave. |
| `MAC32_NOPATCH=1` | Turn the game patches off (to tell a loader bug from a patch bug) |
| `MAC32_STEAMARGS=name` | Log the raw arguments of Steam methods whose names contain this |
| `MAC32_EXE_AS=path` | Tell the program it was started from this path (used to run a Source game with another game's launcher) |

## Project layout

| Folder | What is in it |
|---|---|
| `bin/mac32` | The command-line tool |
| `src/` | The 64-bit engine: loader, mode switch, memory, and the bridges to macOS |
| `guest/` | 32-bit runtime libraries loaded into every program (C++ runtime, strings, streams) |
| `patches/` | Fixes for bugs in specific game builds |
| `tools/` | Bridge generators, test helpers, and the first Rosetta probe |
| `third_party/` | Steamworks interface descriptions (MIT) |
| `docs/` | The journal, screenshots and the project page |

## Contributing

The most helpful thing is a report on how an app runs. Open an issue with the
app's name and version, where you got it, the output of `mac32 check --all <app>`
and the end of its log. To add support for a missing function, see
[CONTRIBUTING.md](CONTRIBUTING.md).

## Known limitations

- mac32 does not touch ownership checks: Steam still checks that you own each
  game.
- mac32 does not include any games or Apple files; you use your own copies.
- Game controllers and voice chat input are not supported yet. QuickTime video
  needs [Apple's QuickTime 7](#quicktime-7), and only MPEG Streamclip has been
  tested with it.
  QuickTime MIDI music (the Movie Toolbox, as OpenTTD's `qtmidi` driver uses it)
  has a first version that has not yet run in an app.
- mac32 does not change anti-cheat. Counter-Strike 1.6 has played on VAC-secured
  servers; games that need an in-memory patch (see above) are best kept to
  servers without VAC, since VAC may treat changed game memory as tampering.
- Handlers for crashes (`SIGSEGV` and the like) are not called, and a handler cannot
  leave with `longjmp`. Other signals arrive.
- Portals can draw with odd graphics ([#5](https://github.com/Shagulka/mac32/issues/5)).
  Other open problems are in the [issues](https://github.com/Shagulka/mac32/issues).

## Credits and license

Made by Boris Khesin, with [Claude](https://claude.com/claude-code) (Anthropic)
as a contributor. Licensed under the [GNU General Public License, version 3 or
later](COPYING); see [NOTICE](NOTICE).

- Steam interface descriptions in `third_party/` come from
  [Steamworks.NET](https://github.com/rlabrecque/Steamworks.NET) (MIT); see
  `third_party/README.md`.
- Several fixes, and most of the Half-Life and Portal 2 patches, come from
  [Valve32](https://github.com/vakesz/Valve32-MacOS) by Gabor Pinkova
  (GPL-3.0-or-later).
- How two threads can share Portal 2's graphics device, the fix for the Source
  engine's worker threads and the way signals are delivered come from
  [32Silicon](https://github.com/JacksonDam/32Silicon) by Jackson Dam (MIT); see
  `third_party/README.md`.
- Carbon windows, menus, alerts and events, the File Manager, CoreFoundation
  streams and much more come from
  [Jayson Virissimo's fork](https://github.com/jaysonvirissimo/mac32), made for
  Deus Ex: Human Revolution. Some of that is from the DiRT 3 launcher below.
- The fixes for `errno`, older Steam saves and games by Feral come from the
  [DiRT 3 launcher](https://github.com/PipeKnight/dirt3-apple-silicon-launcher)
  by PipeKnight (GPL-3.0), those for `errno` also from
  [Jayson Virissimo's fork](https://github.com/jaysonvirissimo/mac32).
- The guest C++ runtime is built from LLVM libunwind and libc++abi
  (Apache-2.0 with LLVM exception).

Portal, Half-Life, Source and Steam are trademarks of Valve Corporation; Mac and
macOS are trademarks of Apple Inc. This project is not made or endorsed by
either.
