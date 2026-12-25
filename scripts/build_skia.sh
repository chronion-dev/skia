#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Build the lean Release Skia static library and stage a consumable tree.
#
#   scripts/build_skia.sh [options]
#
#     --dir <src>       Skia checkout              (default $CHRONION_SKIA_SRC or ./skia-src)
#     --out <dir>       GN build directory         (default <src>/out/Release)
#     --jobs <n>        ninja parallelism          (default: nproc)
#     --deps <mode>     minimal | all | none       (default: minimal)
#     --gen-only        stop after `gn gen`        (validates args, compiles nothing)
#     --dist <dir>      staging root               (default ./dist/skia)
#     --no-collect      skip staging
#
# `minimal` checks out only the upstream repositories behind the enabled codecs
# and text stack (nine of them compile into libskia.a); `all` runs Skia's own
# tools/git-sync-deps; `none` reuses whatever the tree already has.
#
# Staged layout (the CMake config and the .pc file assume it):
#
#   dist/skia/lib/libskia.a
#   dist/skia/include/core/SkCanvas.h        (upstream include/ tree)
#   dist/skia/lib/cmake/ChronionSkia/{ChronionSkiaConfig,ChronionSkiaVersion}.cmake
#   dist/skia/lib/pkgconfig/chronion-skia.pc
#   dist/skia/manifest.txt

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SKIA_SRC:-$REPO_ROOT/skia-src}"
OUT=""
JOBS="$(nproc 2>/dev/null || echo 4)"
DEPS_MODE="minimal"
GEN_ONLY=0
COLLECT=1
DIST=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) SRC="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --deps) DEPS_MODE="$2"; shift 2 ;;
    --gen-only) GEN_ONLY=1; shift ;;
    --dist) DIST="$2"; shift 2 ;;
    --no-collect) COLLECT=0; shift ;;
    -h|--help) sed -n '2,29p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

OUT="${OUT:-$SRC/out/Release}"
DIST="${DIST:-$REPO_ROOT/dist/skia}"

case "$DEPS_MODE" in
  minimal|all|none) : ;;
  *) die "--deps must be minimal, all or none (got '$DEPS_MODE')" ;;
esac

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
# The complete-static-library `skia` target compiles these into libskia.a.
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
  python3 - "$SRC/DEPS" "$1" "$2" <<'PYTHON'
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
      GIT_SYNC_DEPS_SKIP_EMSDK=1 python3 "$SRC/tools/git-sync-deps"
      ;;
  esac
}

sync_deps

# ---------------------------------------------------------------------------
# Toolchain: gn and ninja
# ---------------------------------------------------------------------------
GN="$SRC/bin/gn"
if [ ! -x "$GN" ]; then
  log "fetching gn (bin/fetch-gn)"
  python3 "$SRC/bin/fetch-gn"
fi
[ -x "$GN" ] || die "gn not available at $GN"

NINJA=""
if command -v ninja >/dev/null 2>&1; then
  NINJA="$(command -v ninja)"
elif [ -x "$SRC/third_party/ninja/ninja" ]; then
  NINJA="$SRC/third_party/ninja/ninja"
else
  log "fetching ninja (bin/fetch-ninja)"
  python3 "$SRC/bin/fetch-ninja"
  NINJA="$SRC/third_party/ninja/ninja"
fi
[ -x "$NINJA" ] || die "ninja not available"

# ---------------------------------------------------------------------------
# Configure
# ---------------------------------------------------------------------------
ARGS_FILE="$OUT/args.gn"
mkdir -p "$OUT"
if [ ! -f "$ARGS_FILE" ] || [ "${CHRONION_SKIA_REWRITE_ARGS:-1}" = 1 ]; then
  log "writing $ARGS_FILE"
  cp "$REPO_ROOT/args/skia.gn" "$ARGS_FILE"
  if [ -n "${CHRONION_SKIA_EXTRA_ARGS:-}" ]; then
    printf '%s\n' "$CHRONION_SKIA_EXTRA_ARGS" >> "$ARGS_FILE"
  fi
else
  info "using existing $ARGS_FILE"
fi

log "gn gen $OUT"
( cd "$SRC" && "$GN" gen "$OUT" )

if [ "$GEN_ONLY" = 1 ]; then
  log "generation only (--gen-only)"
  info "args: $ARGS_FILE"
  info "graph: $OUT/build.ninja"
  exit 0
fi

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------
log "ninja skia (-j$JOBS)"
START="$(date +%s)"
set +e
"$NINJA" -C "$OUT" "-j$JOBS" skia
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
      "$(command -v llvm-ar 2>/dev/null || true)" \
      "$(command -v ar 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      AR="$candidate"
      printf '%s\n' "$AR"
      return 0
    fi
  done
  return 1
}

is_thin() {
  [ "$(LC_ALL=C head -c 7 "$1" 2>/dev/null)" = '!<thin>' ]
}

# GNU thin archives only store member paths; a shipped thin archive is a few
# KB of index pointing at objects the consumer does not have. Repack into a
# standalone archive, preferring MRI (the archiver resolves the paths itself)
# and falling back to staging every member under a unique name.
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
  if ! "$ar" t "$thin" > "$stage/members.txt" 2>/dev/null; then
    rm -rf "$stage"
    return 1
  fi
  while IFS= read -r member; do
    [ -n "$member" ] || continue
    case "$member" in
      /*) resolved="$member" ;;
      *)  resolved="$(dirname "$thin")/$member" ;;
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
  "$ar" rcs "$dest" "$stage"/* >/dev/null 2>&1
  local status=$?
  rm -rf "$stage"
  [ "$status" = 0 ] && [ -s "$dest" ] && ! is_thin "$dest"
}

ARCHIVE="$(find "$OUT" -maxdepth 2 -type f -name 'libskia.a' | head -1)"
[ -n "$ARCHIVE" ] || die "libskia.a not found under $OUT"

log "staging artifacts into $DIST"
rm -rf "$DIST"
mkdir -p "$DIST/lib" "$DIST/include" "$DIST/lib/cmake/ChronionSkia" "$DIST/lib/pkgconfig"

if is_thin "$ARCHIVE"; then
  info "fattening thin archive $ARCHIVE"
  fatten_archive "$ARCHIVE" "$DIST/lib/libskia.a" || die "could not repack $ARCHIVE"
else
  cp "$ARCHIVE" "$DIST/lib/libskia.a"
fi

# Headers keep their upstream `include/` prefix: Skia headers include each
# other as "include/core/...", so the staging prefix is the include root.
tar -C "$SRC" -cf - include | tar -C "$DIST" -xf -

cp "$REPO_ROOT/cmake/ChronionSkiaConfig.cmake" "$DIST/lib/cmake/ChronionSkia/"
cat > "$DIST/lib/cmake/ChronionSkia/ChronionSkiaVersion.cmake" <<EOF
# Generated by scripts/build_skia.sh
set(ChronionSkia_VERSION "$CHROMIUM_TAG")
set(ChronionSkia_SKIA_REVISION "$SKIA_REV")
set(ChronionSkia_CHROMIUM_TAG "$CHROMIUM_TAG")
EOF

sed -e "s|@CHRONION_SKIA_VERSION@|$CHROMIUM_TAG|g" \
  "$REPO_ROOT/pkgconfig/chronion-skia.pc.in" \
  > "$DIST/lib/pkgconfig/chronion-skia.pc"

AR_BIN="$(find_ar)" || die "no archiver available for verification"
MEMBERS="$("$AR_BIN" t "$DIST/lib/libskia.a" 2>/dev/null | wc -l)"
TOTAL_BYTES="$(du -sb "$DIST/lib/libskia.a" | cut -f1)"
HEADER_COUNT="$(find "$DIST/include" -name '*.h' | wc -l)"

is_thin "$DIST/lib/libskia.a" && die "thin archive escaped into $DIST"

{
  echo "package=chronion-skia"
  echo "chromium_tag=$CHROMIUM_TAG"
  echo "skia_revision=$SKIA_REV"
  echo "skia_git=$(git -C "$SRC" config --get remote.origin.url || echo unknown)"
  echo "out=$OUT"
  echo "jobs=$JOBS"
  echo "deps=$DEPS_MODE"
  echo "elapsed_seconds=$ELAPSED"
  echo "gn_args_sha256=$(sha256sum "$ARGS_FILE" | cut -d' ' -f1)"
  echo "archive=lib/libskia.a"
  echo "archive_bytes=$TOTAL_BYTES"
  echo "archive_sha256=$(sha256sum "$DIST/lib/libskia.a" | cut -d' ' -f1)"
  echo "archive_members=$MEMBERS"
  echo "headers=$HEADER_COUNT"
  echo "archiver=$AR_BIN"
} > "$DIST/manifest.txt"

log "artifact inventory"
info "lib/libskia.a  $(du -h "$DIST/lib/libskia.a" | cut -f1)  ($MEMBERS members)"
info "include/       $HEADER_COUNT headers"
info "total          $(du -sh "$DIST" | cut -f1) ($(du -sb "$DIST" | cut -f1) bytes)"

# A few KB means only an archive index shipped, never the objects.
[ "$MEMBERS" -gt 0 ] || die "libskia.a has no members"
[ "$TOTAL_BYTES" -ge 1048576 ] \
  || die "libskia.a is only $TOTAL_BYTES bytes (< 1 MB); the archive is not usable"

log "skia OK"
info "revision: $SKIA_REV"
info "staged:   $DIST"
