#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Shallow-fetch Skia at the revision Chromium pins.
#
# Chromium does not tag Skia, so the only authoritative revision for a
# milestone is `skia_revision` in chromium/src/DEPS at that milestone's tag.
# This script downloads that DEPS file, reads the pin, and checks out exactly
# one commit into a throwaway git repository -- no Skia source lives in this
# repository.
#
#   scripts/fetch_skia.sh [--dir <src>] [--revision <sha>] [--chromium-tag <tag>]
#                         [--force] [--deep]
#
# Environment:
#   CHRONION_SKIA_SRC        checkout directory      (default <repo>/skia-src)
#   CHRONION_SKIA_REVISION   skip the DEPS lookup and use this revision
#   CHRONION_CHROMIUM_TAG    Chromium milestone tag  (default 143.0.7499.0)
#   CHRONION_SKIA_GIT        Skia remote             (default skia.googlesource.com)
#
# Idempotent: a checkout already at the pinned revision is left alone.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SKIA_SRC:-$REPO_ROOT/skia-src}"
CHROMIUM_TAG="${CHRONION_CHROMIUM_TAG:-143.0.7499.0}"
SKIA_GIT="${CHRONION_SKIA_GIT:-https://skia.googlesource.com/skia.git}"
REV="${CHRONION_SKIA_REVISION:-}"
FORCE=0
DEEP=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) SRC="$2"; shift 2 ;;
    --revision) REV="$2"; shift 2 ;;
    --chromium-tag) CHROMIUM_TAG="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --deep) DEEP=1; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v git >/dev/null 2>&1 || die "git is required"
command -v curl >/dev/null 2>&1 || die "curl is required"

# gitiles serves base64. GNU coreutils and Git Bash spell it -d, BSD/macOS
# accepts both -d and -D, and python3 is the last resort.
b64decode() {
  base64 -d 2>/dev/null || base64 -D 2>/dev/null \
    || python3 -c 'import base64,sys; sys.stdout.buffer.write(base64.b64decode(sys.stdin.buffer.read()))'
}

DEPS_URL="https://chromium.googlesource.com/chromium/src/+/refs/tags/${CHROMIUM_TAG}/DEPS?format=TEXT"

# read_pinned_revision -> 40-hex skia_revision from Chromium's DEPS
read_pinned_revision() {
  local tmp rev
  tmp="$(mktemp)"
  # DEPS is served base64-encoded by gitiles.
  if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 \
        "$DEPS_URL" | b64decode > "$tmp"; then
    rm -f "$tmp"
    die "could not read DEPS for tag $CHROMIUM_TAG ($DEPS_URL)"
  fi
  rev="$(sed -n \
    "s/^[[:space:]]*[\"']skia_revision[\"'][[:space:]]*:[[:space:]]*[\"']\([0-9a-f]\{40\}\)[\"'].*/\1/p" \
    "$tmp" | head -1)"
  rm -f "$tmp"
  [ -n "$rev" ] || die "no skia_revision found in DEPS for tag $CHROMIUM_TAG"
  printf '%s\n' "$rev"
}

if [ -z "$REV" ]; then
  log "reading skia_revision from Chromium $CHROMIUM_TAG DEPS"
  REV="$(read_pinned_revision)"
  info "pin: $REV"
else
  log "using requested revision"
  info "$REV"
fi

case "$REV" in
  [0-9a-f]*) : ;;
  *) die "revision must be a hex commit, got '$REV'" ;;
esac

if [ -d "$SRC/.git" ] && [ "$FORCE" = 0 ]; then
  HEAD_REV="$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)"
  if [ "$HEAD_REV" = "$REV" ]; then
    log "checkout already at $REV"
    info "$SRC"
    exit 0
  fi
fi

log "fetching $SKIA_GIT"
info "destination: $SRC"
mkdir -p "$SRC"

if [ ! -d "$SRC/.git" ]; then
  git -C "$SRC" init -q
fi
git -C "$SRC" remote add origin "$SKIA_GIT" 2>/dev/null || true
git -C "$SRC" remote set-url origin "$SKIA_GIT"

# googlesource serves arbitrary commits by sha, so a depth-1 fetch of the
# exact revision is enough; the full-history fetch is the fallback for mirrors
# that only allow reachable tips.
if ! git -C "$SRC" cat-file -e "${REV}^{commit}" 2>/dev/null; then
  if [ "$DEEP" = 0 ]; then
    git -C "$SRC" fetch -q --depth 1 --no-tags origin "$REV" 2>/dev/null \
      || git -C "$SRC" fetch -q --no-tags origin "$REV"
  else
    git -C "$SRC" fetch -q --no-tags origin "$REV"
  fi
fi

git -C "$SRC" checkout -q --detach "$REV"
git -C "$SRC" reset -q --hard "$REV"

HEAD_REV="$(git -C "$SRC" rev-parse HEAD)"
[ "$HEAD_REV" = "$REV" ] || die "checkout is at $HEAD_REV, expected $REV"

printf '%s\n' "$REV" > "$SRC/.chronion-skia-revision"

log "done"
info "revision: $HEAD_REV"
info "tree:     $SRC ($(du -sh "$SRC" 2>/dev/null | cut -f1))"
info "next:     scripts/build_skia.sh"
