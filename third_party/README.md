# third_party

- `steam_api_1.65.json`, `steam_api_1.55.json`, `steam_api_1.53.json`: the Steamworks
  SDK interface description (`steam_api.json`) as shipped in Steamworks.NET (master
  at ba71581, SDK 1.65), 20.1.0 and 20.0.0
  (MIT, https://github.com/rlabrecque/Steamworks.NET, CodeGen/steam/). Used only
  to generate the vtable bridge in `src/steam_ifaces.c` (`tools/gen_steam.py`).

  Their MIT license and copyright notice are in `LICENSE-Steamworks.NET.txt`.

- `patches/portal2_drawing_thread.c` and `patches/source_workers.c` have code from 32Silicon by Jackson Dam (MIT,
  https://github.com/JacksonDam/32Silicon). The license and copyright notice are in
  `LICENSE-32Silicon.txt`.

- `guest/cxxrt/build.sh` builds LLVM's libunwind and libc++abi (llvmorg-17.0.6,
  Apache-2.0 WITH LLVM-exception) for i386 from a checkout you provide; no LLVM
  source is kept in this repository.

- `tools/get-ld64.sh` builds Apple's ld64 957.1 (APSL-2.0) from a fixed commit of
  cctools-port (https://github.com/tpoechtrager/cctools-port), only where Xcode's
  linker cannot link i386. It is a build tool: no part of it is in this repository
  or in Mac32.app.
