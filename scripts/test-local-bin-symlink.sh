#!/bin/sh
# Integration tests for the default-build local bin symlink (scripts/local-bin-symlink.zig).
# Runs the default native `zig build` against temporary XDG_BIN_HOME / HOME directories.
set -eu

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"
name=$(basename -- "$repo")
zig_cmd=${ZIG:-./scripts/zig}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/local-bin-symlink.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

base_env_home=${ZIG_GLOBAL_CACHE_DIR:-${HOME}/.cache/zig}
export ZIG_GLOBAL_CACHE_DIR="$base_env_home"

pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'FAIL - %s\n' "$1" >&2; exit 1; }

# 1. Fresh XDG_BIN_HOME: default build creates the symlink and the target runs --version.
xdg="$tmp/fresh"
XDG_BIN_HOME="$xdg" "$zig_cmd" build >/dev/null 2>"$tmp/build.err" || { cat "$tmp/build.err" >&2; fail "fresh build"; }
[ -L "$xdg/$name" ] || fail "fresh build did not create symlink at $xdg/$name"
expected="$repo/zig-out/bin/$name"
[ "$(readlink "$xdg/$name")" = "$expected" ] || fail "fresh symlink target is $(readlink "$xdg/$name"), expected $expected"
"$xdg/$name" --version >/dev/null || fail "fresh symlink target does not run --version"
pass "fresh build creates symlink and target runs --version"

# 2. A second build leaves the existing symlink unchanged.
inode_before=$(ls -di "$xdg/$name" | awk '{print $1}')
sleep 1
XDG_BIN_HOME="$xdg" "$zig_cmd" build >/dev/null 2>"$tmp/build.err" || { cat "$tmp/build.err" >&2; fail "second build"; }
[ "$(readlink "$xdg/$name")" = "$expected" ] || fail "second build changed symlink target"
inode_after=$(ls -di "$xdg/$name" | awk '{print $1}')
[ "$inode_before" = "$inode_after" ] || fail "second build replaced the existing symlink"
pass "second build leaves existing symlink unchanged"

# 3. Existing regular file stays byte-for-byte unchanged.
xdg="$tmp/regular"
mkdir -p "$xdg"
printf 'keep me intact\n' > "$xdg/$name"
before=$(cksum < "$xdg/$name")
XDG_BIN_HOME="$xdg" "$zig_cmd" build >/dev/null 2>"$tmp/build.err" || { cat "$tmp/build.err" >&2; fail "build with existing regular file"; }
[ ! -L "$xdg/$name" ] || fail "build replaced the existing regular file with a symlink"
[ "$(cksum < "$xdg/$name")" = "$before" ] || fail "build changed the existing regular file"
pass "existing regular file stays unchanged"

# 4. Existing broken symlink stays unchanged.
xdg="$tmp/broken"
mkdir -p "$xdg"
ln -s /nonexistent/local-bin-symlink-target "$xdg/$name"
XDG_BIN_HOME="$xdg" "$zig_cmd" build >/dev/null 2>"$tmp/build.err" || { cat "$tmp/build.err" >&2; fail "build with existing broken symlink"; }
[ -L "$xdg/$name" ] || fail "build removed the existing broken symlink"
[ "$(readlink "$xdg/$name")" = "/nonexistent/local-bin-symlink-target" ] || fail "build changed the existing broken symlink"
pass "existing broken symlink stays unchanged"

# 5. Unset XDG_BIN_HOME falls back to HOME/.local/bin.
fake_home="$tmp/home"
mkdir -p "$fake_home"
env -u XDG_BIN_HOME HOME="$fake_home" "$zig_cmd" build >/dev/null 2>"$tmp/build.err" || { cat "$tmp/build.err" >&2; fail "build with unset XDG_BIN_HOME"; }
[ -L "$fake_home/.local/bin/$name" ] || fail "unset XDG_BIN_HOME did not create $HOME/.local/bin/$name"
[ "$(readlink "$fake_home/.local/bin/$name")" = "$expected" ] || fail "HOME fallback symlink has wrong target"
pass "unset XDG_BIN_HOME falls back to HOME/.local/bin"

# 6. Other steps and cross-target builds never touch XDG_BIN_HOME.
xdg="$tmp/untouched"
XDG_BIN_HOME="$xdg" "$zig_cmd" build test >/dev/null 2>"$tmp/build.err" || { cat "$tmp/build.err" >&2; fail "zig build test"; }
[ ! -e "$xdg" ] || fail "zig build test created $xdg"
pass "zig build test does not touch XDG_BIN_HOME"

XDG_BIN_HOME="$xdg" "$zig_cmd" build -Dtarget=x86_64-linux-musl --prefix "$tmp/cross" >/dev/null 2>"$tmp/build.err" || { cat "$tmp/build.err" >&2; fail "cross-target build"; }
[ ! -e "$xdg" ] || fail "cross-target build created $xdg"
pass "cross-target build does not touch XDG_BIN_HOME"

XDG_BIN_HOME="$xdg" "$zig_cmd" build dist --prefix "$tmp/dist" >/dev/null 2>"$tmp/build.err" || { cat "$tmp/build.err" >&2; fail "zig build dist"; }
[ ! -e "$xdg" ] || fail "zig build dist created $xdg"
pass "zig build dist does not touch XDG_BIN_HOME"

if [ "$name" = "agent-detect" ]; then
    XDG_BIN_HOME="$xdg" "$zig_cmd" build dev >/dev/null 2>"$tmp/build.err" || { cat "$tmp/build.err" >&2; fail "zig build dev"; }
    [ ! -e "$xdg" ] || fail "zig build dev created $xdg"
    pass "zig build dev does not touch XDG_BIN_HOME"
fi

printf 'all local-bin-symlink integration tests passed for %s\n' "$name"
