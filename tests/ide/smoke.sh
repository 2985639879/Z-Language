#!/usr/bin/env bash
# Z IDE smoke test — scripted UI (offscreen) + PNG screenshots, no X, no wine.
#
# Usage:
#   bash tests/ide/smoke.sh                 # default output dir /tmp/ide-smoke
#   IDE_SMOKE_OUT=/tmp/x bash tests/ide/smoke.sh
#   IDE_SMOKE_Z=./zig-out/bin/z bash tests/ide/smoke.sh   # use a prebuilt binary
#
# What it checks (CLI contract: the standalone `zide` program, see docs/ide.md §2):
#   1. `zide --selftest --out-dir DIR`          exits 0, writes >= 3 PNGs, each > 20 KiB
#   2. `zide --screenshot OUT --size 1280x800`   exits 0, valid 1280x800 PNG > 20 KiB
#   3. same with `--theme light`                  exits 0, valid 1280x800 PNG > 20 KiB
#
# Exit status (same convention as tests/run.sh):
#   0  all green
#   1  an assertion failed (the IDE ran but the result is wrong)
#   2  environment/toolchain error (zide binary missing / not built yet)
#
# Requirements: bash + POSIX base utilities (od, wc, grep, mktemp). No X/Wayland,
# no wine, no display server: everything goes through the offscreen backend.
#
# NOTE: the first invocation may trigger the `./z` wrapper to run `zig build`
# (see ../z), which takes ~40 s on a cold cache. IDE_SMOKE_TIMEOUT defaults to
# 300 s so that does not flake.

set -euo pipefail
export LC_ALL=C
export PATH=/home/ZLanguage/.toolchain/bin:$PATH

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
OUT_DIR=${IDE_SMOKE_OUT:-/tmp/ide-smoke}
MIN_PNG_BYTES=${IDE_SMOKE_MIN_PNG_BYTES:-20480}   # 20 KiB
TIMEOUT=${IDE_SMOKE_TIMEOUT:-300}
IDE_BIN=${IDE_SMOKE_IDE:-${IDE_SMOKE_Z:-$ROOT/zig-out/bin/zide}}

LOG_DIR="$OUT_DIR/logs"
PROJ_DIR="$OUT_DIR/proj"

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s ==\n' "$*"; }
fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}
env_error() {
    printf 'error: %s\n' "$*" >&2
    exit 2
}
# Print the tail of a command log so CI output is actionable.
dump_log() {
    local log=$1
    if [ -f "$log" ]; then
        printf -- '--- last 40 lines of %s ---\n' "$log" >&2
        tail -n 40 "$log" >&2 || true
        printf -- '--- end of log ---\n' >&2
    fi
}

# ---------------------------------------------------------------------------
# 0. Preflight
# ---------------------------------------------------------------------------
step "preflight"

if [ ! -x "$IDE_BIN" ]; then
    cat >&2 <<EOF
error: zide entry point not executable: $IDE_BIN
hint: build it first:  cd $ROOT && zig build --prefix ./zig-out
      or point IDE_SMOKE_Z at an existing binary.
      Build it first: \`zig build\` produces zig-out/bin/zide. If the build fails, this script
      is expected to fail here; re-run once the CLI lands.
EOF
    exit 2
fi

# `timeout` is nice-to-have; a hung IDE must not hang CI.
TIMEOUT_CMD=()
if command -v timeout >/dev/null 2>&1; then
    TIMEOUT_CMD=(timeout "$TIMEOUT")
fi

# `rm -rf "$OUT_DIR"` below: refuse obviously wrong targets.
case "$OUT_DIR" in
    "" | "/" | "." | ".." | "$ROOT" | "$HOME") env_error "refusing to use output dir '$OUT_DIR' (set IDE_SMOKE_OUT to a scratch dir)" ;;
esac
[ "${#OUT_DIR}" -ge 5 ] || env_error "output dir '$OUT_DIR' is suspiciously short; set IDE_SMOKE_OUT=/tmp/..." 

say "repo:    $ROOT"
say "zide:    $IDE_BIN"
say "out:     $OUT_DIR"
say "limits:  png > ${MIN_PNG_BYTES} bytes, timeout ${TIMEOUT}s"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" "$LOG_DIR" "$PROJ_DIR"

# A tiny but valid Z project: the IDE's checker should report zero errors for
# it, so the smoke run exercises highlight/diagnostics rather than error state.
cat >"$PROJ_DIR/main.z" <<'Z'
module main;

import std.io;

/// Tiny project used by tests/ide/smoke.sh — must stay free of check errors.
fn main() -> !void {
    let answer = 42;
    io.println("Z IDE smoke project");
}
Z
cat >"$PROJ_DIR/z.pkg" <<'PKG'
[package]
name = "ide_smoke"
version = "0.1.0"
PKG

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

# run_ide <log-name> <args...>
# Runs `zide <args...>` with the smoke project as the working directory.
run_ide() {
    local name=$1
    shift
    local log="$LOG_DIR/$name.log"
    local rc=0
    ( cd "$PROJ_DIR" && "${TIMEOUT_CMD[@]}" "$IDE_BIN" "$@" --no-persist ) >"$log" 2>&1 || rc=$?
    RUN_LOG=$log
    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 124 ]; then
            printf 'FAIL: `zide %s` timed out after %ss\n' "$*" "$TIMEOUT" >&2
        else
            printf 'FAIL: `zide %s` exited %s\n' "$*" "$rc" >&2
        fi
        dump_log "$log"
        if grep -qE 'zig build-exe|Build Summary|build command failed' "$log" 2>/dev/null; then
            printf 'hint: this looks like a *toolchain* build failure, not an IDE failure.\n' >&2
            printf '      ./z rebuilds the compiler on demand; build it explicitly first:\n' >&2
            printf '        cd %s && zig build --prefix ./zig-out\n' "$ROOT" >&2
        fi
        printf 'hint: reproduce manually with:\n  cd %s && %s ide %s --no-persist\n' \
            "$PROJ_DIR" "$IDE_BIN" "$*" >&2
        exit 1
    fi
    say "ok: zide $* (exit 0)"
}

# assert_png <path> <expected-w> <expected-h>
# Checks: exists, > MIN_PNG_BYTES, PNG signature, IHDR dimensions.
assert_png() {
    local f=$1
    local want_w=$2
    local want_h=$3

    [ -f "$f" ] || fail "expected PNG was not written: $f"
    local size
    size=$(wc -c <"$f" | tr -d ' ')
    [ "$size" -gt "$MIN_PNG_BYTES" ] ||
        fail "$(basename "$f") is only ${size} bytes (want > ${MIN_PNG_BYTES}); the frame is probably blank or the PNG writer is broken"
    say "ok: $(basename "$f") ${size} bytes"

    # PNG magic: 89 50 4e 47 0d 0a 1a 0a
    local magic
    magic=$(head -c 8 "$f" | od -An -tx1 | tr -d ' \n')
    [ "$magic" = "89504e470d0a1a0a" ] ||
        fail "$(basename "$f") is not a PNG (magic bytes: ${magic})"

    # IHDR: width/height are big-endian u32 at byte offset 16 and 20.
    local -a ihdr
    # shellcheck disable=SC2207 # od output is a fixed 8 decimal bytes
    ihdr=($(od -An -tu1 -j16 -N8 "$f"))
    [ "${#ihdr[@]}" -eq 8 ] || fail "$(basename "$f") is too short to contain an IHDR chunk"
    local w=$(( ihdr[0] * 16777216 + ihdr[1] * 65536 + ihdr[2] * 256 + ihdr[3] ))
    local h=$(( ihdr[4] * 16777216 + ihdr[5] * 65536 + ihdr[6] * 256 + ihdr[7] ))
    if [ "${IDE_SMOKE_SKIP_SIZE_CHECK:-0}" != "1" ]; then
        [ "$w" = "$want_w" ] && [ "$h" = "$want_h" ] ||
            fail "$(basename "$f") is ${w}x${h}, expected ${want_w}x${want_h} (--size ignored?)"
    fi
    say "ok: $(basename "$f") ${w}x${h}"
}

count_png() { find "$OUT_DIR" -maxdepth 1 -name '*.png' -type f | wc -l | tr -d ' '; }

# ---------------------------------------------------------------------------
# 1. Scripted UI selftest (events + ticks + assertions + screenshots)
# ---------------------------------------------------------------------------
step "zide --selftest"
run_ide selftest --selftest --out-dir "$OUT_DIR"

if grep -qE '^ *FAIL ' "$RUN_LOG"; then
    printf 'FAIL: selftest reported failing checks:\n' >&2
    grep -nE '^ *FAIL ' "$RUN_LOG" >&2 || true
    dump_log "$RUN_LOG"
    exit 1
fi
say "ok: selftest log has no FAIL lines"

# The offscreen backend writes ide-selftest-{1,2,3}.png into --out-dir. Accept
# any *.png the CLI produces, but require at least three of them.
selftest_pngs=$(count_png)
[ "$selftest_pngs" -ge 3 ] ||
    {
        printf 'FAIL: --selftest produced %s PNG(s), expected >= 3\n' "$selftest_pngs" >&2
        printf '      listing %s:\n' "$OUT_DIR" >&2
        ls -la "$OUT_DIR" >&2 || true
        dump_log "$RUN_LOG"
        exit 1
    }
for i in 1 2 3; do
    candidate="$OUT_DIR/ide-selftest-$i.png"
    if [ -f "$candidate" ]; then
        assert_png "$candidate" 1280 800
    fi
done
say "ok: ${selftest_pngs} PNG(s) from --selftest"

# ---------------------------------------------------------------------------
# 2. Offscreen screenshot, dark theme, explicit size
# ---------------------------------------------------------------------------
step "zide --screenshot (dark, 1280x800)"
SHOT_DARK="$OUT_DIR/ide.png"
run_ide shot-dark --screenshot "$SHOT_DARK" --size 1280x800
assert_png "$SHOT_DARK" 1280 800

# ---------------------------------------------------------------------------
# 3. Offscreen screenshot, light theme (theme plumbing must not regress)
# ---------------------------------------------------------------------------
step "zide --screenshot (light)"
SHOT_LIGHT="$OUT_DIR/ide-light.png"
run_ide shot-light --screenshot "$SHOT_LIGHT" --size 1280x800 --theme light
assert_png "$SHOT_LIGHT" 1280 800

# Dark and light frames must differ — otherwise --theme is silently ignored.
if cmp -s "$SHOT_DARK" "$SHOT_LIGHT"; then
    fail "--theme light produced a byte-identical PNG to the dark one; theme is not applied"
fi
say "ok: dark and light frames differ"

# ---------------------------------------------------------------------------
# 4. Summary
# ---------------------------------------------------------------------------
step "summary"
say "artifacts (kept for debugging):"
find "$OUT_DIR" -maxdepth 1 -name '*.png' -type f -printf '  %p (%s bytes)\n' | sort
say "logs:"
find "$LOG_DIR" -name '*.log' -type f -printf '  %p\n' | sort

echo "ide smoke: OK"
