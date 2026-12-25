#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Build the lean Release Skia static library for one platform and stage a
# consumable tree.
#
#   scripts/build_skia.sh [options]
#
#     --platform <p>    linux-x64 | macos-arm64 | windows-x64 | auto (default)
#     --dir <src>       Skia checkout      (default $CHRONION_SKIA_SRC or ./skia-src)
#     --out <dir>       GN build directory (default <src>/out/Release)
#     --jobs <n>        ninja parallelism  (default: nproc)
#     --deps <mode>     minimal | all | none (default: minimal)
#     --clang-win <d>   LLVM root holding clang-cl (windows; default: detect)
#     --gen-only        stop after `gn gen` (validates args, compiles nothing)
#     --dist <dir>      staging root       (default ./dist/skia)
#     --no-collect      skip staging
#
# `minimal` checks out only the upstream repositories behind the enabled codecs
# and text stack (nine of them compile into the archive); `all` runs Skia's own
# tools/git-sync-deps; `none` reuses whatever the tree already has.
#
# <out>/args.gn is composed from args/skia.gn plus args/<platform>.gn, so one
# lean configuration covers every target. The archive is libskia.a on Linux and
# macOS, skia.lib on Windows (clang-cl + lld-link /lib).
#
# Staged layout (the CMake config and the .pc file assume it):
#
#   dist/skia/lib/libskia.a            (skia.lib on Windows)
#   dist/skia/include/core/SkCanvas.h  (upstream include/ tree)
#   dist/skia/lib/cmake/ChronionSkia/{ChronionSkiaConfig,ChronionSkiaVersion}.cmake
#   dist/skia/lib/pkgconfig/chronion-skia.pc
#   dist/skia/manifest.txt

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
START_DIR="$(pwd)"
SRC="${CHRONION_SKIA_SRC:-$REPO_ROOT/skia-src}"
OUT=""
JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
DEPS_MODE="minimal"
GEN_ONLY=0
COLLECT=1
DIST=""
PLATFORM="${CHRONION_SKIA_PLATFORM:-auto}"
CLANG_WIN_ARG="${CHRONION_CLANG_WIN:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --platform) PLATFORM="$2"; shift 2 ;;
    --dir) SRC="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --deps) DEPS_MODE="$2"; shift 2 ;;
    --clang-win) CLANG_WIN_ARG="$2"; shift 2 ;;
    --gen-only) GEN_ONLY=1; shift ;;
    --dist) DIST="$2"; shift 2 ;;
    --no-collect) COLLECT=0; shift ;;
    -h|--help) sed -n '2,36p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# sha256sum is GNU, shasum is macOS, and Git Bash may ship neither.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    "$PYTHON" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
  fi
}

# du -sb is GNU-only; stat spells size -c %s on GNU and -f %z on BSD/macOS.
file_bytes() {
  if stat -c %s "$1" >/dev/null 2>&1; then
    stat -c %s "$1"
  else
    stat -f %z "$1"
  fi
}

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

OUT="${OUT:-$SRC/out/Release}"
DIST="${DIST:-$REPO_ROOT/dist/skia}"

# gn and ninja run with the Skia checkout as their working directory, so a
# relative --out or --dist must be pinned to where the script was invoked.
absolutize() {
  case "$1" in
    /*|[A-Za-z]:[\\/]*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "$START_DIR" "$1" ;;
  esac
}
OUT="$(absolutize "$OUT")"
DIST="$(absolutize "$DIST")"

case "$DEPS_MODE" in
  minimal|all|none) : ;;
  *) die "--deps must be minimal, all or none (got '$DEPS_MODE')" ;;
esac

# ---------------------------------------------------------------------------
# Platform
# ---------------------------------------------------------------------------
detect_platform() {
  local os arch
  case "$(uname -s)" in
    Linux*) os=linux ;;
    Darwin*) os=macos ;;
    MINGW*|MSYS*|CYGWIN*) os=windows ;;
    *) die "unsupported host: $(uname -s)" ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64) arch=x64 ;;
    arm64|aarch64) arch=arm64 ;;
    *) die "unsupported host CPU: $(uname -m)" ;;
  esac
  printf '%s-%s\n' "$os" "$arch"
}

[ "$PLATFORM" = auto ] && PLATFORM="$(detect_platform)"
case "$PLATFORM" in
  linux-x64)
    LIB_NAME="libskia.a"
    PKG_PRIVATE_LIBS="-ldl -lm -lpthread"
    ;;
  macos-arm64)
    LIB_NAME="libskia.a"
    PKG_PRIVATE_LIBS="-framework ApplicationServices -framework OpenGL -lobjc"
    ;;
  windows-x64)
    LIB_NAME="skia.lib"
    PKG_PRIVATE_LIBS="-lopengl32 -lgdi32 -lole32 -loleaut32 -lfontsub -luser32 -lusp10"
    ;;
  *)
    die "unknown platform '$PLATFORM' (linux-x64, macos-arm64, windows-x64)"
    ;;
esac

# Native tools (gn, ninja, python) do not understand MSYS paths like /d/a/x.
native_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$1"
  else
    printf '%s\n' "$1"
  fi
}

# ---------------------------------------------------------------------------
# Python
# ---------------------------------------------------------------------------
PYTHON=""
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1; then
    PYTHON="$candidate"
    break
  fi
done
[ -n "$PYTHON" ] || die "python is required"

# GN runs exec_script() with a hardcoded "python3"; Git Bash on Windows only
# guarantees "python". A copy of the interpreter under that name is inherited
# by gn and ninja through PATH.
if [ "$PLATFORM" = windows-x64 ] && ! command -v python3 >/dev/null 2>&1; then
  shim="$REPO_ROOT/.tmp/pyshim"
  mkdir -p "$shim"
  cp "$(command -v "$PYTHON")" "$shim/python3.exe"
  export PATH="$shim:$PATH"
  info "python3 shim: $shim/python3.exe"
fi

# ---------------------------------------------------------------------------
# Source checkout
# ---------------------------------------------------------------------------
if [ ! -f "$SRC/DEPS" ] || [ ! -d "$SRC/.git" ]; then
  log "no Skia checkout at $SRC; running fetch_skia.sh"
  CHRONION_SKIA_SRC="$SRC" bash "$REPO_ROOT/scripts/fetch_skia.sh" --dir "$SRC"
fi

SKIA_REV="$(git -C "$SRC" rev-parse HEAD 2>/dev/null || echo unknown)"
CHROMIUM_TAG="${CHRONION_CHROMIUM_TAG:-143.0.7499.0}"

# ---------------------------------------------------------------------------
# Third-party deps
# ---------------------------------------------------------------------------
# The complete-static-library `skia` target compiles these into the archive.
# Every one of them is bundled (args/skia.gn sets skia_use_system_*=false), so
# their sources must be present; everything else in Skia's DEPS is only needed
# by the tools/tests/demos this build does not produce.
MINIMAL_DEPS=(
  dng_sdk
  expat
  freetype
  harfbuzz
  icu
  libjpeg-turbo
  libpng
  libwebp
  piex
  wuffs
  zlib
)

# Skia's DEPS is a Python literal. Read one `third_party/externals/<name>`
# entry with a regex rather than executing the file; both quote styles appear
# across milestones and the colon may be preceded by alignment spaces.
deps_field() {   # deps_field <name> <url|rev>
  "$PYTHON" - "$SRC/DEPS" "$1" "$2" <<'PYTHON'
import re
import sys

path, name, field = sys.argv[1], sys.argv[2], sys.argv[3]
pattern = re.compile(
    r"""^[ \t]*["']third_party/externals/%s["'][ \t]*:[ \t]*"""
    r"""["']([^"']+)@([0-9a-f]{40})["']""" % re.escape(name),
    re.M,
)
match = pattern.search(open(path, encoding="utf-8").read())
if not match:
    sys.exit(1)
print(match.group(1) if field == "url" else match.group(2))
PYTHON
}

checkout_dep() {
  local name="$1" dir="$SRC/third_party/externals/$1" url rev
  url="$(deps_field "$name" url)" || { warn "no URL for $name in DEPS"; return 1; }
  rev="$(deps_field "$name" rev)" || { warn "no revision for $name in DEPS"; return 1; }

  if [ -d "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" = "$rev" ]; then
    info "present  $name @ ${rev:0:12}"
    return 0
  fi

  mkdir -p "$(dirname "$dir")"
  [ -d "$dir/.git" ] || git init -q "$dir"
  git -C "$dir" remote add origin "$url" 2>/dev/null || true
  git -C "$dir" remote set-url origin "$url"
  if ! git -C "$dir" cat-file -e "${rev}^{commit}" 2>/dev/null; then
    git -C "$dir" fetch -q --depth 1 --no-tags origin "$rev" 2>/dev/null \
      || git -C "$dir" fetch -q --no-tags origin "$rev"
  fi
  git -C "$dir" checkout -q --detach "$rev"
  info "fetched  $name @ ${rev:0:12}"
}

sync_deps() {
  case "$DEPS_MODE" in
    none)
      log "skipping dependency sync (--deps none)"
      ;;
    minimal)
      log "syncing minimal dependency set (${#MINIMAL_DEPS[@]} repositories)"
      local name failed=0
      for name in "${MINIMAL_DEPS[@]}"; do
        checkout_dep "$name" || failed=$((failed + 1))
      done
      [ "$failed" = 0 ] || die "$failed dependency checkout(s) failed"
      ;;
    all)
      log "syncing every DEPS entry (Skia tools/git-sync-deps)"
      ( cd "$SRC" && GIT_SYNC_DEPS_SKIP_EMSDK=1 "$PYTHON" tools/git-sync-deps )
      ;;
  esac
}

sync_deps

# ---------------------------------------------------------------------------
# Toolchain: gn and ninja
# ---------------------------------------------------------------------------
first_exec() {
  local candidate
  for candidate in "$@"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

GN="$(first_exec "$SRC/bin/gn" "$SRC/bin/gn.exe" || true)"
if [ -z "$GN" ]; then
  log "fetching gn (bin/fetch-gn)"
  ( cd "$SRC" && "$PYTHON" bin/fetch-gn )
  GN="$(first_exec "$SRC/bin/gn" "$SRC/bin/gn.exe" || true)"
fi
[ -n "$GN" ] || die "gn not available under $SRC/bin"

NINJA="$(first_exec "$(command -v ninja 2>/dev/null || true)" \
                     "$SRC/third_party/ninja/ninja" \
                     "$SRC/third_party/ninja/ninja.exe" || true)"
if [ -z "$NINJA" ]; then
  log "fetching ninja (bin/fetch-ninja)"
  ( cd "$SRC" && "$PYTHON" bin/fetch-ninja )
  NINJA="$(first_exec "$SRC/third_party/ninja/ninja" \
                       "$SRC/third_party/ninja/ninja.exe" || true)"
fi
[ -n "$NINJA" ] || die "ninja not available"

# ---------------------------------------------------------------------------
# Configure
# ---------------------------------------------------------------------------
CLANG_WIN=""
if [ "$PLATFORM" = windows-x64 ]; then
  if [ -n "$CLANG_WIN_ARG" ]; then
    CLANG_WIN="$CLANG_WIN_ARG"
  else
    for candidate in clang-cl clang-cl.exe; do
      if command -v "$candidate" >/dev/null 2>&1; then
        CLANG_WIN="$(native_path "$(dirname "$(dirname "$(command -v "$candidate")")")")"
        break
      fi
    done
    if [ -z "$CLANG_WIN" ] && [ -d "C:/Program Files/LLVM" ]; then
      CLANG_WIN="C:/Program Files/LLVM"
    fi
  fi
  CLANG_WIN="${CLANG_WIN%/}"
  if [ -n "$CLANG_WIN" ]; then
    info "clang-cl root: $CLANG_WIN"
  else
    warn "no clang-cl found; Skia will fall back to MSVC cl.exe"
  fi
fi

ARGS_FILE="$OUT/args.gn"
OVERLAY="$REPO_ROOT/args/$PLATFORM.gn"
[ -f "$OVERLAY" ] || die "missing args overlay: $OVERLAY"

mkdir -p "$OUT"
log "composing $ARGS_FILE ($PLATFORM)"
{
  cat "$REPO_ROOT/args/skia.gn"
  printf '\n# ---- platform overlay: %s ----\n' "$PLATFORM"
  cat "$OVERLAY"
  if [ -n "$CLANG_WIN" ]; then
    printf '\nclang_win = "%s"\n' "$CLANG_WIN"
  fi
  if [ -n "${CHRONION_SKIA_EXTRA_ARGS:-}" ]; then
    printf '\n# ---- extra args ----\n%s\n' "$CHRONION_SKIA_EXTRA_ARGS"
  fi
} > "$ARGS_FILE"

log "gn gen $OUT"
( cd "$SRC" && "$GN" gen "$(native_path "$OUT")" )

if [ "$GEN_ONLY" = 1 ]; then
  log "generation only (--gen-only)"
  info "platform: $PLATFORM"
  info "args:     $ARGS_FILE"
  info "graph:    $OUT/build.ninja"
  exit 0
fi

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------
log "ninja skia (-j$JOBS, $PLATFORM)"
START="$(date +%s)"
set +e
"$NINJA" -C "$(native_path "$OUT")" "-j$JOBS" skia
NINJA_STATUS=$?
set -e
ELAPSED=$(( $(date +%s) - START ))
info "ninja exit $NINJA_STATUS after ${ELAPSED}s"
[ "$NINJA_STATUS" = 0 ] || die "skia build failed (ninja exit $NINJA_STATUS)"

# ---------------------------------------------------------------------------
# Collect
# ---------------------------------------------------------------------------
[ "$COLLECT" = 1 ] || { log "build done (--no-collect)"; exit 0; }

AR=""
find_ar() {
  [ -n "$AR" ] && { printf '%s\n' "$AR"; return 0; }
  local candidate
  for candidate in \
      "$SRC/third_party/llvm-build/Release+Asserts/bin/llvm-ar" \
      "${CLANG_WIN:+$CLANG_WIN/bin/llvm-ar.exe}" \
      "$(command -v llvm-ar 2>/dev/null || true)" \
      "$(command -v llvm-ar.exe 2>/dev/null || true)" \
      "$(command -v ar 2>/dev/null || true)" \
      "$(command -v lib.exe 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      AR="$candidate"
      printf '%s\n' "$AR"
      return 0
    fi
  done
  return 1
}

# llvm-ar/ar read GNU and COFF archives; lib.exe needs /list and prints CRLF.
archive_members() {
  local archive="$1" ar
  ar="$(find_ar)" || return 1
  case "$(basename "$ar")" in
    lib.exe|lib) "$ar" /nologo /list "$archive" ;;
    *)           "$ar" t "$archive" ;;
  esac
}

is_thin() {
  [ "$(LC_ALL=C head -c 7 "$1" 2>/dev/null)" = '!<thin>' ]
}

# GNU thin archives only store member paths; a shipped thin archive is a few KB
# of index pointing at objects the consumer does not have. Repack into a
# standalone archive, preferring MRI (the archiver resolves the paths itself)
# and falling back to staging every member under a unique name. MSVC archives
# from lld-link/lib.exe are already complete, so this is a no-op there.
fatten_archive() {
  local thin="$1" dest="$2" ar stage member resolved index=0
  ar="$(find_ar)" || return 1
  mkdir -p "$(dirname "$dest")"
  rm -f "$dest"

  if printf 'CREATE %s\nADDLIB %s\nSAVE\nEND\n' "$dest" "$thin" \
       | "$ar" -M >/dev/null 2>&1 && [ -s "$dest" ] && ! is_thin "$dest"; then
    return 0
  fi

  stage="$(mktemp -d)"
  if ! archive_members "$thin" > "$stage/members.txt" 2>/dev/null; then
    rm -rf "$stage"
    return 1
  fi
  while IFS= read -r member; do
    member="${member%$'\r'}"
    [ -n "$member" ] || continue
    case "$member" in
      /*|[A-Za-z]:*) resolved="$member" ;;
      *) resolved="$(dirname "$thin")/$member" ;;
    esac
    if [ ! -f "$resolved" ]; then
      warn "missing thin member: $resolved"
      rm -rf "$stage"
      return 1
    fi
    index=$((index + 1))
    cp "$resolved" "$stage/$(printf '%06d' "$index")_$(basename "$resolved")"
  done < "$stage/members.txt"
  if [ "$index" = 0 ]; then
    rm -rf "$stage"
    return 1
  fi
  if ! "$ar" rcs "$dest" "$stage"/* >/dev/null 2>&1; then
    rm -rf "$stage"
    return 1
  fi
  rm -rf "$stage"
  [ -s "$dest" ] && ! is_thin "$dest"
}

ARCHIVE=""
for candidate in "$LIB_NAME" libskia.a skia.lib skia.a; do
  ARCHIVE="$(find "$OUT" -maxdepth 2 -type f -name "$candidate" | head -1)"
  [ -n "$ARCHIVE" ] && break
done
[ -n "$ARCHIVE" ] || die "no Skia archive under $OUT (looked for $LIB_NAME)"

log "staging artifacts into $DIST"
rm -rf "$DIST"
mkdir -p "$DIST/lib" "$DIST/include" "$DIST/lib/cmake/ChronionSkia" "$DIST/lib/pkgconfig"

if is_thin "$ARCHIVE"; then
  info "fattening thin archive $ARCHIVE"
  fatten_archive "$ARCHIVE" "$DIST/lib/$LIB_NAME" || die "could not repack $ARCHIVE"
else
  cp "$ARCHIVE" "$DIST/lib/$LIB_NAME"
fi

# Headers keep their upstream `include/` prefix: Skia headers include each
# other as "include/core/...", so the staging prefix is the include root.
tar -C "$SRC" -cf - include | tar -C "$DIST" -xf -

cp "$REPO_ROOT/cmake/ChronionSkiaConfig.cmake" "$DIST/lib/cmake/ChronionSkia/"
cat > "$DIST/lib/cmake/ChronionSkia/ChronionSkiaVersion.cmake" <<EOF
# Generated by scripts/build_skia.sh
set(ChronionSkia_VERSION "$CHROMIUM_TAG")
set(ChronionSkia_PLATFORM "$PLATFORM")
set(ChronionSkia_ARCHIVE "$LIB_NAME")
set(ChronionSkia_SKIA_REVISION "$SKIA_REV")
set(ChronionSkia_CHROMIUM_TAG "$CHROMIUM_TAG")
EOF

sed -e "s|@CHRONION_SKIA_VERSION@|$CHROMIUM_TAG|g" \
    -e "s|@CHRONION_SKIA_PLATFORM@|$PLATFORM|g" \
    -e "s|@CHRONION_SKIA_PRIVATE_LIBS@|$PKG_PRIVATE_LIBS|g" \
  "$REPO_ROOT/pkgconfig/chronion-skia.pc.in" \
  > "$DIST/lib/pkgconfig/chronion-skia.pc"

MEMBERS="$(archive_members "$DIST/lib/$LIB_NAME" 2>/dev/null | grep -c . || true)"
TOTAL_BYTES="$(file_bytes "$DIST/lib/$LIB_NAME")"
HEADER_COUNT="$(find "$DIST/include" -name '*.h' | wc -l | tr -d ' ')"

if is_thin "$DIST/lib/$LIB_NAME"; then
  die "thin archive escaped into $DIST"
fi

{
  echo "package=chronion-skia"
  echo "platform=$PLATFORM"
  echo "chromium_tag=$CHROMIUM_TAG"
  echo "skia_revision=$SKIA_REV"
  echo "skia_git=$(git -C "$SRC" config --get remote.origin.url || echo unknown)"
  echo "out=$OUT"
  echo "jobs=$JOBS"
  echo "deps=$DEPS_MODE"
  echo "elapsed_seconds=$ELAPSED"
  echo "gn_args_sha256=$(sha256_of "$ARGS_FILE")"
  echo "archive=lib/$LIB_NAME"
  echo "archive_bytes=$TOTAL_BYTES"
  echo "archive_sha256=$(sha256_of "$DIST/lib/$LIB_NAME")"
  echo "archive_members=$MEMBERS"
  echo "headers=$HEADER_COUNT"
  echo "private_libs=$PKG_PRIVATE_LIBS"
} > "$DIST/manifest.txt"

log "artifact inventory"
info "lib/$LIB_NAME  $(du -h "$DIST/lib/$LIB_NAME" | cut -f1)  ($MEMBERS members)"
info "include/       $HEADER_COUNT headers"
info "total          $(du -sh "$DIST" | cut -f1) ($(du -sk "$DIST" | cut -f1) KB)"

# A few KB means only an archive index shipped, never the objects.
[ "$MEMBERS" -gt 0 ] || die "$LIB_NAME has no members"
[ "$TOTAL_BYTES" -ge 1048576 ] \
  || die "$LIB_NAME is only $TOTAL_BYTES bytes (< 1 MB); the archive is not usable"

log "skia OK ($PLATFORM)"
info "revision: $SKIA_REV"
info "staged:   $DIST"
