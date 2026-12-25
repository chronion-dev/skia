# chronion-skia

A **lightweight Release factory** for Skia — the 2D graphics library behind
Chromium's renderer.

This repository does not carry Skia's source code. It carries the handful of
files needed to fetch upstream Skia at the revision Chromium
**143.0.7499.0** pins, configure a lean static Release build for Linux, macOS
and Windows, and publish the archive with its headers, a CMake package config
and a pkg-config file.

```text
chronion-skia/
├── args/skia.gn                     GN arguments shared by every platform
├── args/linux-x64.gn                target_os/target_cpu/compiler overlay
├── args/macos-arm64.gn              "
├── args/windows-x64.gn              "
├── cmake/ChronionSkiaConfig.cmake   find_package(ChronionSkia CONFIG)
├── pkgconfig/chronion-skia.pc.in    pkg-config template
├── scripts/fetch_skia.sh            shallow-fetch Skia at the pinned revision
├── scripts/build_skia.sh            sync deps, gn gen, ninja skia, stage artifacts
└── .github/workflows/build.yml      workflow_dispatch: build 1..3 platforms (and release)
```

## Platforms

| Target | Runner | Archive | Link-time OS libraries | Status |
| --- | --- | --- | --- | --- |
| `linux-x64` | `ubuntu-latest` | `libskia.a` (25 MB, 1161 members) | `-ldl -lm -lpthread` | required, green |
| `macos-arm64` | `macos-latest` | `libskia.a` (15 MB, 1177 members) | `-framework ApplicationServices -framework OpenGL -lobjc` | required, green |
| `windows-x64` | `windows-2022` | `skia.lib` (25 MB, 1131 members) | `Gdi32 Ole32 OleAut32 FontSub User32 Usp10 Opengl32` | required, green |

The archive itself is identical in content on all three: the same lean
configuration, the same bundled codecs, the same public headers. Only the
toolchain (clang vs clang-cl), the archive container (GNU ar vs lld-link /lib)
and the OS ports differ.

## What the build produces

| Path | Contents |
| --- | --- |
| `dist/skia/lib/libskia.a` | complete (non-thin) static archive (Linux, macOS) |
| `dist/skia/lib/skia.lib` | complete COFF archive (Windows) |
| `dist/skia/include/` | Skia public headers (`include/core`, `include/gpu`, ...) |
| `dist/skia/lib/cmake/ChronionSkia/` | CMake package config + version file |
| `dist/skia/lib/pkgconfig/chronion-skia.pc` | pkg-config metadata |
| `dist/skia/manifest.txt` | platform, revision, GN args hash, sizes, member counts |

The `skia` target is a `component` in a non-component build, so GN produces a
*complete* static library: the bundled third-party objects (libpng, zlib,
libjpeg-turbo, libwebp, wuffs, expat, freetype, dng_sdk, piex) are inside the
archive. Consumers only add the OS libraries listed above.

## Why the pin comes from Chromium's DEPS

Chromium does not tag Skia. The only authoritative revision for a Chromium
milestone is `skia_revision` in `chromium/src/DEPS` at that milestone's tag, so
`scripts/fetch_skia.sh` reads it from

```text
https://chromium.googlesource.com/chromium/src/+/refs/tags/143.0.7499.0/DEPS?format=TEXT
```

and checks that one commit out (shallow). For 143.0.7499.0 that is
`a839328c50995c75a55251653e546704d9b1b596`. Override with
`CHRONION_SKIA_REVISION` or the `skia_revision` workflow input.

## Local build

Requirements: `git`, `curl`, Python 3, a C++20 compiler (`clang`, or `clang-cl`
on Windows), `ninja` (or let `bin/fetch-ninja` install it), ~10 GB free disk.

```sh
git clone https://github.com/chronion-dev/skia.git
cd skia

scripts/fetch_skia.sh          # shallow clone into ./skia-src at the pinned rev
scripts/build_skia.sh          # sync deps, gn gen, ninja skia, stage dist/skia
```

`build_skia.sh` detects the host platform (`linux-x64`, `macos-arm64`,
`windows-x64`); pass `--platform` to build for a different one, which requires a
matching toolchain.

Options:

```text
scripts/fetch_skia.sh [--dir <src>] [--revision <sha>] [--chromium-tag <tag>] [--force]
scripts/build_skia.sh [--platform linux-x64|macos-arm64|windows-x64|auto]
                      [--dir <src>] [--out <build-dir>] [--jobs <n>]
                      [--deps minimal|all|none] [--clang-win <llvm-root>]
                      [--gen-only] [--dist <dir>]
```

`--deps minimal` (the default) checks out only the eleven upstream
repositories behind the enabled codecs and text stack — nine of them compile
into the archive, and ICU and HarfBuzz back the module targets that the same
GN graph parses; `--deps all` runs Skia's own `tools/git-sync-deps` and pulls
every DEPS entry; `--deps none` reuses whatever is already in the tree.

`--gen-only` stops after `gn gen`, which is the fast way to validate the
argument files against a new Skia revision (or a new platform) without
compiling.

### Windows notes

`windows-2022` rather than `windows-latest`: the Visual Studio 2026 image
ships an MSVC STL that rejects clang-cl older than 22 (STL1000) while its LLVM
is 20, and `args/windows-x64.gn` also passes the STL's
`_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH` opt-out.

Skia's `is_win` selects its MSVC toolchain. When `clang_win` is set — the
script appends it from `CHRONION_CLANG_WIN`, from `--clang-win`, or from the
`clang-cl` on `PATH` — that toolchain uses **clang-cl + lld-link /lib** and the
output is `skia.lib`. Without it, Skia falls back to `cl.exe` and `lib.exe`.

GN runs `exec_script()` through `python3`, which Git Bash on Windows does not
always provide; the script copies the interpreter to a `python3.exe` shim under
`.tmp/pyshim` and prepends it to `PATH`. Paths handed to `gn` and `ninja` are
converted with `cygpath -m` so the native binaries see `D:/...` instead of
`/d/...`.

### macOS notes

`is_mac` forces clang and Skia locates the Xcode SDK itself
(`gn/find_xcode_sysroot.py`), so no `-isysroot` is passed from here. The build
is Metal-free and Dawn-free; Ganesh keeps the CGL native interface, which is
why consumers link `OpenGL.framework`.

## The build is lean on purpose

`args/skia.gn` is a Release static configuration shared by every platform; the
`args/<platform>.gn` overlays add only `target_os`, `target_cpu`, the compiler
and `-g0`:

* `is_debug=false`, `is_official_build=true`, `is_component_build=false` —
  no debug info, no dev-build defaults, one archive. Skia has no
  `symbol_level` argument (that is a Chromium build arg), so the overlays use
  `extra_cflags = [ "-g0" ]` where the compiler takes it; `is_official_build`
  already drops the `debug_symbols` config.
* `skia_enable_tools=false`, `skia_compile_modules=false`,
  `skia_compile_sksl_tests=false` — no `dm`, `nanobench`, `viewer`, `skiaserve`
  or SkSL test corpus.
* `skia_enable_pdf=false`, `skia_use_dawn=false`, `skia_enable_graphite=false`,
  `skia_use_vulkan=false`, `skia_use_angle=false`, `skia_use_direct3d=false`,
  `skia_use_metal=false`, `skia_use_perfetto=false`, `skia_use_libavif=false`,
  `skia_use_libjxl_decode=false`, `skia_build_rust_targets=false` — the GPU
  backend stays Ganesh/GL (which needs no system GL at build time) and the
  unused codecs are dropped.
* `skia_use_system_*=false` for zlib, libpng, libjpeg-turbo, libwebp,
  freetype2, expat, harfbuzz and ICU. Upstream defaults these to the *system*
  copies when `is_official_build=true`; the archive would then be a stub that
  silently needs `-lpng -lfreetype -licuuc ...` at link time. Bundling keeps
  the archive self-contained and the build hermetic on every platform.

`skia_use_fontconfig=false` and `skia_use_x11=false`: the embedder supplies its
own font manager and windowing. Turn them back on in `args/skia.gn` if you want
Skia's FontConfig font manager (it then also needs `-lfontconfig`).

## CI

`.github/workflows/build.yml` is `workflow_dispatch` only. It plans a matrix
from the `target` input, then builds each selected platform on its own runner.

| Input | Default | Meaning |
| --- | --- | --- |
| `target` | `all` | `all`, `linux-x64`, `macos-arm64` or `windows-x64` |
| `skia_revision` | *(blank)* | override the revision read from Chromium's DEPS |
| `deps` | `minimal` | `minimal`, `all` or `none` |
| `jobs` | `4` | ninja parallelism |
| `publish_release` | `false` | attach each platform archive to a GitHub Release |
| `release_tag` | `143.0.7499.0` | Release tag to create or update |

```sh
# everything, publishing to the 143.0.7499.0 release
gh workflow run build.yml -R chronion-dev/skia \
  -f target=all -f publish_release=true -f release_tag=143.0.7499.0

# one platform, when only that one needs rebuilding
gh workflow run build.yml -R chronion-dev/skia -f target=windows-x64
```

All three platforms are required. The matrix carries a per-entry
`tolerate_failure` flag (`continue-on-error`) so one platform can be tolerated
temporarily while an upstream runner-image change is absorbed, without editing
the job.

Artifacts are named per platform:

```text
chronion-skia-143.0.7499.0-linux-x64.tar.gz
chronion-skia-143.0.7499.0-macos-arm64.tar.gz
chronion-skia-143.0.7499.0-windows-x64.zip
```

Each matrix job uploads its own asset to the same release, so one release tag
carries all three.

## Consuming the artifact

CMake (platform libraries are handled by the config):

```cmake
find_package(ChronionSkia CONFIG REQUIRED)
target_link_libraries(my_renderer PRIVATE Chronion::Skia)
```

pkg-config:

```sh
pkg-config --cflags --libs chronion-skia
```

Manual, Linux/macOS:

```sh
c++ -I<prefix>/include my_app.cc <prefix>/lib/libskia.a -ldl -lm -lpthread
```

Manual, Windows (MSVC/clang-cl):

```bat
cl /I<prefix> /I<prefix>\include my_app.cc <prefix>\lib\skia.lib ^
   Gdi32.lib Ole32.lib OleAut32.lib FontSub.lib User32.lib Usp10.lib Opengl32.lib
```

## Updating the pin

1. Change the default `CHRONION_CHROMIUM_TAG` in `scripts/fetch_skia.sh` (and
   the tag in the README/workflow) to the new milestone.
2. Run `scripts/build_skia.sh --gen-only` — a removed or renamed GN argument
   fails at `gn gen`, before anything compiles.
3. Run the full build and cut a Release tagged with the milestone.

## License

BSD-3-Clause (see `LICENSE`). Skia itself is BSD-3-Clause; the checkout is
fetched at build time and is not redistributed as source from this repository.
