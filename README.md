# chronion-skia

A **lightweight Release factory** for Skia — the 2D graphics library behind
Chromium's renderer.

This repository does not carry Skia's source code. It carries the handful of
files needed to fetch upstream Skia at the revision Chromium
**143.0.7499.0** pins, configure a lean static Release build, and publish
`libskia.a` with its headers, a CMake package config and a pkg-config file.

```text
chronion-skia/
├── args/skia.gn                     GN arguments for the Release static build
├── cmake/ChronionSkiaConfig.cmake   find_package(ChronionSkia CONFIG)
├── pkgconfig/chronion-skia.pc.in    pkg-config template
├── scripts/fetch_skia.sh            shallow-fetch Skia at the pinned revision
├── scripts/build_skia.sh            sync deps, gn gen, ninja skia, stage artifacts
└── .github/workflows/build.yml      workflow_dispatch: build (and optionally release)
```

## What the build produces

| Path | Contents |
| --- | --- |
| `dist/skia/lib/libskia.a` | complete (non-thin) static archive |
| `dist/skia/include/` | Skia public headers (`include/core`, `include/gpu`, ...) |
| `dist/skia/lib/cmake/ChronionSkia/` | CMake package config + version file |
| `dist/skia/lib/pkgconfig/chronion-skia.pc` | pkg-config metadata |
| `dist/skia/manifest.txt` | revision, GN args hash, sizes, member counts |

The `skia` target is a `component` in a non-component build, so GN produces a
*complete* static library: the bundled third-party objects (libpng, zlib,
libjpeg-turbo, libwebp, wuffs, expat, freetype, harfbuzz, ICU, dng_sdk, piex)
are inside `libskia.a`. Consumers need only `-ldl -lm -lpthread`.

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

Requirements: Linux x64, `git`, `curl`, `python3`, a C++20 compiler
(`clang`), `ninja` (or let `bin/fetch-ninja` install it), ~10 GB free disk.

```sh
git clone https://github.com/chronion-dev/skia.git
cd skia

scripts/fetch_skia.sh          # shallow clone into ./skia-src at the pinned rev
scripts/build_skia.sh          # sync deps, gn gen, ninja skia, stage dist/skia
```

Options:

```text
scripts/fetch_skia.sh [--dir <src>] [--revision <sha>] [--chromium-tag <tag>] [--force]
scripts/build_skia.sh [--dir <src>] [--out <build-dir>] [--jobs <n>]
                      [--deps minimal|all|none] [--gen-only] [--dist <dir>]
```

`--deps minimal` (the default) checks out only the eleven upstream
repositories behind the enabled codecs and text stack — nine of them compile
into `libskia.a`, and ICU and HarfBuzz back the module targets that the same
GN graph parses; `--deps all` runs Skia's own `tools/git-sync-deps` and pulls
every DEPS entry; `--deps none` reuses whatever is already in the tree.

`--gen-only` stops after `gn gen`, which is the fast way to validate the
argument file against a new Skia revision without compiling.

## The build is lean on purpose

`args/skia.gn` is a Release static configuration:

* `is_debug=false`, `is_official_build=true`, `is_component_build=false` —
  no debug info, no dev-build defaults, one archive. Skia has no
  `symbol_level` argument (that is a Chromium build arg), so the equivalent is
  `extra_cflags = [ "-g0" ]`; `is_official_build` already drops the
  `debug_symbols` config.
* `skia_enable_tools=false`, `skia_compile_modules=false`,
  `skia_compile_sksl_tests=false` — no `dm`, `nanobench`, `viewer`, `skiaserve`
  or SkSL test corpus.
* `skia_enable_pdf=false`, `skia_use_dawn=false`, `skia_enable_graphite=false`,
  `skia_use_vulkan=false`, `skia_use_angle=false`, `skia_use_perfetto=false`,
  `skia_use_libavif=false`, `skia_use_libjxl_decode=false`,
  `skia_build_rust_targets=false` — the GPU backend stays Ganesh/GL (which
  needs no system GL at build time) and the unused codecs are dropped.
* `skia_use_system_*=false` for zlib, libpng, libjpeg-turbo, libwebp,
  freetype2, expat, harfbuzz and ICU. Upstream defaults these to the *system*
  copies when `is_official_build=true`; the archive would then be a stub that
  silently needs `-lpng -lfreetype -licuuc ...` at link time. Bundling keeps
  `libskia.a` self-contained and the build hermetic.

`skia_use_fontconfig=false` and `skia_use_x11=false`: the embedder supplies its
own font manager and windowing. Turn them back on in `args/skia.gn` if you want
Skia's FontConfig font manager (it then also needs `-lfontconfig`).

## CI

`.github/workflows/build.yml` is `workflow_dispatch` only:

| Input | Default | Meaning |
| --- | --- | --- |
| `skia_revision` | *(blank)* | override the revision read from Chromium's DEPS |
| `deps` | `minimal` | `minimal`, `all` or `none` |
| `jobs` | `4` | ninja parallelism |
| `publish_release` | `false` | attach the tarball to a GitHub Release |
| `release_tag` | `143.0.7499.0` | Release tag to create or update |

```sh
gh workflow run build.yml -R chronion-dev/skia
gh run watch
gh workflow run build.yml -R chronion-dev/skia \
  -f publish_release=true -f release_tag=143.0.7499.0
```

Every run uploads `chronion-skia-linux-x64-<sha>` as a workflow artifact;
`publish_release` additionally uploads `chronion-skia-linux-x64.tar.gz` to the
Release.

## Consuming the artifact

CMake:

```cmake
find_package(ChronionSkia CONFIG REQUIRED)
target_link_libraries(my_renderer PRIVATE Chronion::Skia)
```

pkg-config:

```sh
pkg-config --cflags --libs chronion-skia
```

Manual:

```sh
c++ -I<prefix>/include my_app.cc <prefix>/lib/libskia.a -ldl -lm -lpthread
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
