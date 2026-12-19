#!/usr/bin/env bash
# Europium build orchestration — Google official toolchain edition (D13).
#
# Replaces the upstream shell's build.sh. WHY: the shell's build used a
# privately-built vanilla LLVM pinned per-release, which (a) needed NINE
# compatibility patches (bindgen trio, clang-version-check, unsupported-flags,
# rust-nightly shims, v8-sanitizer revert, clang-format path), and (b) made
# every major Chromium bump wait for someone to hand-build a matching LLVM.
# Chromium's own tools/clang/scripts/update.py and tools/rust/update_rust.py
# download Google's official prebuilt toolchain for the EXACT checked-out
# revision — self-matching forever, zero compat patches (same move Helium
# made). Trust trade-off accepted by PM 2026-08-29: toolchain now comes from
# Google's bucket over TLS (like the PGO profile). The built browser talks to
# Google only for the two security components allowed by D20 (docs/09).
#
# Toolchain fetch runs on the PRISTINE tree (before domain substitution would
# rewrite the download URLs inside those scripts) — same ordering as Helium.
#
# Prereqs (run first, both idempotent):
#   scripts/install-custom-patches.sh
#   scripts/pin-pgo-profile.sh
#
# Usage: scripts/build-europium.sh [path-to-clone] [arch]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLONE="${1:-$HERE/ungoogled-chromium-macos}"
ARCH="${2:-arm64}"
MAIN="$CLONE/ungoogled-chromium"
SRC="$CLONE/build/src"
CACHE="$CLONE/build/download_cache"
SERIES="$CLONE/patches/series"

# depot_tools needs python <= 3.13
export PATH="/opt/homebrew/opt/python@3.13/libexec/bin:$PATH"

[ -f "$MAIN/chromium_version.txt" ] || { echo "error: core submodule missing" >&2; exit 1; }
echo "==> Building Europium $(cat "$MAIN/chromium_version.txt") ($ARCH)"

# ANGLE's Metal backend compiles its internal shaders with `xcrun metal`
# (angle_metal_internal_shaders_to_air). Since Xcode 26 the Metal compiler is a
# separate component tied to the Xcode build, and Xcode's automatic updates do
# not bring it along: after the updates to 27.2 (2026-11-01) and 27.3
# (2026-12-15), ninja stopped a few minutes in with "missing Metal Toolchain".
# WHY here: checked before the out dir is wiped, so a missing component costs
# seconds and leaves the previous build intact. The output is matched in a
# variable, not piped to grep, because pipefail is on (see 873c799).
_metal_rc=0
_metal_out="$(xcrun metal --version 2>&1)" || _metal_rc=$?
if [ "$_metal_rc" != 0 ] || [[ "$_metal_out" != *"metal version"* ]]; then
  echo "error: Xcode's Metal toolchain is missing or broken (xcrun metal rc=$_metal_rc):" >&2
  echo "$_metal_out" | sed 's/^/       /' >&2
  echo "       Install it with: xcodebuild -downloadComponent MetalToolchain (about 840 MB, no admin needed)" >&2
  exit 1
fi
echo "==> Metal toolchain: ${_metal_out%%$'\n'*}"

# Every build is from-scratch for the out dir (same policy as upstream).
rm -rf "$SRC/out"
mkdir -p "$CACHE"

echo "==> Fetching Chromium source (clone.py; depot_tools pinned via DEPS)"
# Call clone.py directly: the shell's retrieve_and_unpack_resource.sh was only
# a thin wrapper around it, and upstream deleted/rewrote that wrapper in their
# 152 update — going straight to the core utility survives such refactors.
case "$ARCH" in
  arm64) _clone_platform="mac-arm" ;;
  *)     _clone_platform="mac" ;;
esac
# Run from $CLONE with a RELATIVE output dir (as the core repo's own CI does:
# `clone.py -o chromium_src`). WHY: depot_tools.patch rewrites DEPS'
# gclient_gn_args_file "src/build/config/gclient_args.gni" by swapping "src"
# for the -o value, and the depot_tools pinned by Chromium 155 rejects any
# gclient_gn_args_file that is absolute ("Must be a relative path without '..'
# traversal"). gclient's root is clone.py's cwd (GCLIENT_FILE is absolute), so
# build/src from $CLONE resolves to the same $SRC as before.
case "$SRC" in "$CLONE"/*) ;; *) echo "error: $SRC must lie inside $CLONE" >&2; exit 1 ;; esac
# One-time migration: .gclient_entries written by the absolute-path runs is
# keyed by absolute paths; with the new relative names gclient would treat every
# old key as a removed dep and `sync -D` could delete the freshly synced
# checkouts. It is only bookkeeping, so drop it when it is in the old form.
_entries="$SRC/uc_staging/.gclient_entries"
if [ -f "$_entries" ] && grep -q "^  '/" "$_entries"; then
  echo "==> Dropping absolute-path .gclient_entries (one-time migration to relative clone path)"
  rm -f "$_entries"
fi
(cd "$CLONE" && python3 "$MAIN/utils/clone.py" -p "$_clone_platform" -o "${SRC#"$CLONE"/}")
# When a DEPS entry disappears (153 dropped third_party/aria-practices), gclient
# moves the stale checkout's .git aside as old_<path>.git in ITS cwd — this
# repo's root before 155, $CLONE since. Pure leftover metadata; sweep it so it
# never lands in git status.
for leftover in "$HERE"/old_*build_src_*.git "$CLONE"/old_*build_src_*.git; do
  [ -e "$leftover" ] || continue
  echo "==> Removing gclient leftover $(basename "$leftover")"; rm -rf "$leftover"
done

echo "==> Pruning binaries"
python3 "$MAIN/utils/prune_binaries.py" "$SRC" "$MAIN/pruning.list"

echo "==> Fetching Google's official toolchain (matched to this revision)"
pushd "$SRC" >/dev/null
python3 tools/rust/update_rust.py
for pkg in clang objdump clang-tidy libclang; do
  python3 tools/clang/scripts/update.py --package "$pkg"
done
third_party/node/update_node_binaries
if [ "$ARCH" = arm64 ] && [ -d third_party/node/mac/node-darwin-arm64 ]; then
  mkdir -p third_party/node/mac_arm64
  rm -rf third_party/node/mac_arm64/node-darwin-arm64
  mv third_party/node/mac/node-darwin-arm64 third_party/node/mac_arm64/
fi
# Chromium 155: V8's metagen action (v8_use_metagen_instance_types, on by
# default) harvests instance types through libclang's Python bindings and
# declares //third_party/llvm-libclang/{lib/libclang.dylib,bindings/python/
# clang/*.py} as inputs. That package is a DEPS `gcs` dep, and ungoogled's
# patched gclient skips gcs downloads, so ninja would stop on missing files.
# Fetch the exact object DEPS pins for this host and verify its sha256 — same
# bucket and trust as the clang package above. (Arch instead points
# v8_metagen_libclang_* at a system libclang; turning metagen off would leave
# Google's official build configuration.)
case "$(uname -m)" in
  arm64)  _gcs_dir="Mac_arm64" ;;
  x86_64) _gcs_dir="Mac" ;;
  *) echo "unsupported host: $(uname -m)" >&2; exit 1 ;;
esac
read -r _libclang_obj _libclang_sha < <(python3 - DEPS "$_gcs_dir" <<'PY'
import re, sys
deps, d = open(sys.argv[1]).read(), sys.argv[2]
m = re.search(r"'src/third_party/llvm-libclang':\s*\{.*?\n  \},", deps, re.S)
o = m and re.search(r"'object_name':\s*'(%s/[^']+)',\s*'sha256sum':\s*'([0-9a-f]{64})'" % re.escape(d), m.group(0))
print(*(o.groups() if o else ()))
PY
)
[ -n "${_libclang_sha:-}" ] || { echo "error: llvm-libclang $_gcs_dir object not found in DEPS" >&2; exit 1; }
echo "==> libclang for V8 metagen: $_libclang_obj"
_libclang_tar="$CACHE/$(basename "$_libclang_obj")"
if [ ! -f "$_libclang_tar" ] || ! shasum -a 256 -c -s <<<"$_libclang_sha  $_libclang_tar"; then
  curl -fsSL -o "$_libclang_tar.part" "https://storage.googleapis.com/chromium-browser-clang/$_libclang_obj"
  shasum -a 256 -c -s <<<"$_libclang_sha  $_libclang_tar.part" \
    || { rm -f "$_libclang_tar.part"; echo "error: llvm-libclang sha256 mismatch" >&2; exit 1; }
  mv "$_libclang_tar.part" "$_libclang_tar"
fi
rm -rf third_party/llvm-libclang && mkdir -p third_party/llvm-libclang
tar -xJf "$_libclang_tar" -C third_party/llvm-libclang
[ -f third_party/llvm-libclang/lib/libclang.dylib ] && [ -f third_party/llvm-libclang/bindings/python/clang/cindex.py ] \
  || { echo "error: llvm-libclang layout unexpected after extract" >&2; exit 1; }
popd >/dev/null

echo "==> Dropping the 9 vanilla-toolchain compat patches from series"
for p in build-bindgen build-bindgen-target-override bindgen-disable-static \
         disable-clang-version-check fix-build-with-rust fix-clang-format-path \
         set-rustc-nightly-capability disable-unsupported-llvm-flags \
         revert-v8-sanitizer-changes; do
  /usr/bin/sed -i '' "\|^ungoogled-chromium/macos/$p\.patch$|d" "$SERIES"
done

echo "==> Applying patches"
python3 "$MAIN/utils/patches.py" apply "$SRC" "$MAIN/patches" "$CLONE/patches"

echo "==> Domain substitution"
# Two exemptions, applied to a copy of the core's domain_regex.list (the core
# submodule stays clean). A patch can't do either: patches apply BEFORE
# substitution and would just be re-substituted. Each upstream rule must appear
# exactly once, so an upstream edit or fix of it stops the build for re-review
# instead of silently shipping the old behaviour.
#
# Rule 5 (chromium*.org) -> exempt chromiumapp.org (D17, docs/08). WHY: it also
# rewrites chrome.identity's redirect host <id>.chromiumapp.org into
# <id>.ch40m1umapp.qjz9zk, a redirect_uri no OAuth server has registered, so
# every extension's launchWebAuthFlow fails. The Claude extension keeps its
# tokens in storage.session and silently re-authorizes this way after each
# restart, so it was logged out after every Europium update. chromiumapp.org
# is only a sentinel the browser intercepts, not a service we talk to. Same
# fix as Helium 6af846d, with a narrower lookahead than its (?!app).
#
# Rule 2 (google*.com) -> exempt the component updater's endpoint
# https://update.googleapis.com/ (D20, docs/09). WHY: Europium lets exactly two
# components update again - CRLSet (Google's emergency certificate revocations)
# and PKI Metadata (CT log list, Chrome Root Store) - see
# patches/enable-security-component-updates.patch, which allowlists them. The
# exemption only matches that URL written out with its scheme; in 156 that is
# component_updater_url_constants.cc plus two files the macOS build doesn't
# compile (activity_reporter, report_activity=false; and ash).
_regex="$CLONE/build/domain_regex.europium.list"
python3 - "$MAIN/domain_regex.list" "$_regex" <<'PY'
import sys
overrides = [
    (r'chromium([A-Za-z\-]*?\\*?)\.org#ch40m1um\g<1>.qjz9zk',
     r'chromium(?!app\\*?\.org)([A-Za-z\-]*?\\*?)\.org#ch40m1um\g<1>.qjz9zk',
     'D17 (docs/08)'),
    (r'google([A-Za-z\-]*?\\*?)\.com(?!mon)#9oo91e\g<1>.qjz9zk',
     r'google(?!(?<=//update\.google)apis\.com/)([A-Za-z\-]*?\\*?)\.com(?!mon)#9oo91e\g<1>.qjz9zk',
     'D20 (docs/09)'),
]
src, dst = sys.argv[1:]
lines = open(src).read().split('\n')
for old, new, why in overrides:
    if lines.count(old) != 1:
        sys.exit(f"error: expected rule {old!r} exactly once in {src}, found {lines.count(old)};"
                 f" upstream changed it - re-review {why}, then update or drop this override")
    lines = [new if l == old else l for l in lines]
open(dst, 'w').write('\n'.join(lines))
PY
python3 "$MAIN/utils/domain_substitution.py" apply -r "$_regex" \
  -f "$MAIN/domain_substitution.list" "$SRC"
# D17: both halves of the redirect must agree: the renderer binding that hands
# the URL to extensions, and the browser-side matcher that intercepts it.
for f in chrome/renderer/resources/extensions/identity_custom_bindings.js \
         chrome/browser/extensions/api/identity/identity_launch_web_auth_flow_function.cc; do
  grep -q 'chromiumapp\.org' "$SRC/$f" && ! grep -q 'ch40m1umapp' "$SRC/$f" \
    || { echo "error: $f does not use chromiumapp.org after substitution (D17)" >&2; exit 1; }
done
# D20: the component updater must point at the real endpoint, and the
# allowlist patch must be in the tree (without it the exemption would be inert,
# with it but without the exemption the updater would talk to a dead host).
grep -q '"https://update\.googleapis\.com/service/update2/json"' \
    "$SRC/components/component_updater/component_updater_url_constants.cc" \
  && [ -f "$SRC/components/update_client/europium_allowed_components.h" ] \
  || { echo "error: component updater URL or allowlist missing after substitution (D20)" >&2; exit 1; }

echo "==> GN args"
mkdir -p "$SRC/out/Default"
cat "$MAIN/flags.gn" "$CLONE/flags.macos.gn" > "$SRC/out/Default/args.gn"
echo "target_cpu = \"$ARCH\"" >> "$SRC/out/Default/args.gn"
# Chromium 159 added enterprise_cdp_attribution (default is_mac): DevTools then
# calls enterprise_connectors::CdpActorSessionTracker, but its .cc is compiled
# only with safe_browsing_mode == 1 or enterprise_cloud_content_analysis, both
# off here, so the framework link fails on undefined symbols. The core repo's
# Linux CI never sees it (the flag is false off mac). WHY turn it off rather than
# patch: it only attributes CDP sessions in enterprise security-event reports,
# which ungoogled cannot send anyway; gn's --fail-on-unused-args will flag this
# line once Chromium drops the arg.
echo "enterprise_cdp_attribution = false" >> "$SRC/out/Default/args.gn"
grep -q "^pgo_data_path=" "$SRC/out/Default/args.gn" \
  || { echo "error: pgo_data_path missing — run scripts/pin-pgo-profile.sh first" >&2; exit 1; }

# Pin the macOS SDK to the exact version Chromium's own official builds use
# (mac_sdk_official_version in build/config/mac/mac_sdk.gni). WHY: left alone,
# gn takes whatever xcrun reports, i.e. the newest SDK inside Xcode.app. Xcode
# 27.0 GM (installed 2026-09-15) ships an SDK whose .tbd stubs list the new
# `arm64e.x1` target; 153's pinned lld (llvmorg-24-init-3796) predates LLVM's
# support for it and rejects every stub as "malformed file ... unknown target",
# so nothing links. The official version is what Google's bots build this
# revision with, hence the one SDK known to match this toolchain. Xcode's SDK
# dir is searched first, then the Command Line Tools' (Apple leaves older SDKs
# there). No matching SDK installed -> keep the default and say so: newer SDKs
# usually work, and did until Xcode 27.0 GM. GN insists the SDK path lie inside
# the out dir (build/config/mac/BUILD.gn "sdk_inputs"), so hand it a symlink in
# sdk/xcode_links/ exactly as sdk_info.py does for Xcode's own SDK. (find_sdk.py
# still reports Xcode's newest version for DTSDKName in Info.plist; cosmetic,
# compile and link use the pinned SDK.)
_sdk_official="$(sed -n 's/^ *mac_sdk_official_version = "\([^"]*\)".*/\1/p' "$SRC/build/config/mac/mac_sdk.gni" | head -1)"
[ -n "$_sdk_official" ] || { echo "error: mac_sdk_official_version not found in build/config/mac/mac_sdk.gni" >&2; exit 1; }
_sdk_path=""
for _d in "$(xcode-select -p)/Platforms/MacOSX.platform/Developer/SDKs" /Library/Developer/CommandLineTools/SDKs; do
  for _s in "$_d"/MacOSX*.sdk; do
    [ -d "$_s" ] || continue
    [ "$(/usr/libexec/PlistBuddy -c 'Print Version' "$_s/SDKSettings.plist" 2>/dev/null)" = "$_sdk_official" ] || continue
    _sdk_path="$(cd "$_s" && pwd -P)"; break 2
  done
done
if [ -n "$_sdk_path" ]; then
  echo "==> macOS SDK: $_sdk_official at $_sdk_path (Chromium's official SDK version)"
  mkdir -p "$SRC/out/Default/sdk/xcode_links"
  ln -sfn "$_sdk_path" "$SRC/out/Default/sdk/xcode_links/MacOSX${_sdk_official}.sdk"
  echo "mac_sdk_path = \"//out/Default/sdk/xcode_links/MacOSX${_sdk_official}.sdk\"" >> "$SRC/out/Default/args.gn"
else
  echo "==> macOS SDK: no $_sdk_official SDK installed; using Xcode's default $(xcrun --show-sdk-version) (may be newer than this toolchain's lld understands)"
fi

# Dawn's Tint source generator needs a Go toolchain. Read the exact version
# Dawn itself pins in its DEPS (never goes stale — Helium's technique).
_cipd="$SRC/third_party/depot_tools/cipd"
case "$(uname -m)" in
  arm64)  _go_platform="mac-arm64" ;;
  x86_64) _go_platform="mac-amd64" ;;
  *) echo "unsupported host: $(uname -m)" >&2; exit 1 ;;
esac
_go_version="$(sed -n "s/.*'dawn_go_version': '\\([^']*\\)'.*/\\1/p" "$SRC/third_party/dawn/DEPS" | head -1)"
[ -n "$_go_version" ] || { echo "error: dawn_go_version not found in dawn/DEPS" >&2; exit 1; }
echo "==> Go for Dawn: $_go_version"
printf 'infra/3pp/tools/go/%s %s\n' "$_go_platform" "$_go_version" | \
  "$_cipd" ensure -cache-dir "$CACHE/cipd" \
    -root "$SRC/third_party/dawn/tools/golang/$_go_platform" -ensure-file -

# Chromium 153 made the WebUI TypeScript compiler a prebuilt cipd package
# (chromium/third_party/typescript/<platform>, see third_party/typescript/tsgo.gni)
# that only gclient installs; ninja fails at once without lib/tsc. Install the
# exact version DEPS pins, same mechanism as the Go step above. (Arch instead
# patches tsgo off and uses a system tsc — more moving parts than one cipd pull.)
_ts_platform="${_go_platform}"   # same mac-arm64 / mac-amd64 naming
_ts_version="$(python3 - "$SRC/DEPS" "$_ts_platform" <<'PY'
import re, sys
deps = open(sys.argv[1]).read()
m = re.search(r"'src/third_party/typescript/%s/src':\s*\{.*?'version':\s*'([^']+)'" % re.escape(sys.argv[2]), deps, re.S)
print(m.group(1) if m else "")
PY
)"
[ -n "$_ts_version" ] || { echo "error: typescript cipd version for $_ts_platform not found in DEPS" >&2; exit 1; }
echo "==> TypeScript (tsc) for WebUI: $_ts_version"
printf 'chromium/third_party/typescript/%s %s\n' "$_ts_platform" "$_ts_version" | \
  "$_cipd" ensure -cache-dir "$CACHE/cipd" \
    -root "$SRC/third_party/typescript/$_ts_platform/src" -ensure-file -
[ -x "$SRC/third_party/typescript/$_ts_platform/src/lib/tsc" ] \
  || { echo "error: tsc missing after cipd ensure" >&2; exit 1; }

# Chromium 154: ungoogled's core dropped the hunk of build-with-wasm-rollup.patch
# that swapped DevTools' esbuild bundler for rollup (devtools-frontend's
# bundle.gni was rewritten), so ninja now needs the prebuilt esbuild binary
# that devtools-frontend's own DEPS pins as a cipd package — gclient-only again,
# and prune_binaries.py deletes it besides. Install the pinned version where
# scripts/build/esbuild.js and bundle.gni expect it; it must match the
# node_modules/esbuild JS package, which checks the binary's version.
_esbuild_version="$(python3 - "$SRC/third_party/devtools-frontend/src/DEPS" <<'PY'
import re, sys
deps = open(sys.argv[1]).read()
m = re.search(r"'third_party/esbuild':\s*\{.*?'version':\s*'([^']+)'", deps, re.S)
print(m.group(1) if m else "")
PY
)"
[ -n "$_esbuild_version" ] || { echo "error: esbuild cipd version not found in devtools-frontend DEPS" >&2; exit 1; }
echo "==> esbuild for DevTools: $_esbuild_version"
printf 'infra/3pp/tools/esbuild/%s %s\n' "$_go_platform" "$_esbuild_version" | \
  "$_cipd" ensure -cache-dir "$CACHE/cipd" \
    -root "$SRC/third_party/devtools-frontend/src/third_party/esbuild" -ensure-file -
[ -x "$SRC/third_party/devtools-frontend/src/third_party/esbuild/esbuild" ] \
  || { echo "error: esbuild missing after cipd ensure" >&2; exit 1; }

cd "$SRC"
echo "==> Bootstrapping GN"
# Chromium 159's GN (gn-review 27780) made build/gen.py fetch a hermetic
# Fuchsia clang through `cipd ensure` whenever CXX is unset on mac/linux, and
# we have no cipd (the core repo hit the same thing in clone.py). WHY CXX:
# gen.py skips the download when CXX is set and then defaults LD to CXX and AR
# to `ar` — exactly what an unset CXX meant through 158 (Xcode's clang++ from
# PATH), so the bootstrapped gn is built the same way as before.
CXX="${CXX:-clang++}" ./tools/gn/bootstrap/bootstrap.py -o out/Default/gn --skip-generate-buildfiles
# NOTE: no build_bindgen.py — Google's rust package ships a prebuilt bindgen.

echo "==> gn gen"
# Chromium 153 pointed .gn's script_executable at a hermetic CPython that only
# gclient installs (cipd infra/3pp/tools/cpython3 -> third_party/cpython3/host,
# which ungoogled's pruning list deletes anyway). WHY not fetch it: every build
# action already ran on the system python3 (python@3.13 via PATH above) through
# 152, and Arch / ungoogled-chromium-windows both revert 153 to the system
# interpreter with a patch. --script-executable does the same without a patch;
# GN bakes it into the ninja files so actions use it too.
_py3="$(command -v python3)"
echo "==> script_executable: $_py3 ($("$_py3" --version 2>&1))"
./out/Default/gn gen out/Default --fail-on-unused-args --script-executable="$_py3"

# Chromium 155: V8's metagen action shells out to `gn desc` to recover
# v8_base_without_compiler's compile flags. It looks for gn at
# buildtools/mac/gn (the gclient-only cipd binary, absent here) and then on
# PATH — where a Homebrew gn of another version, or none, would be found. And
# `gn desc` re-evaluates the build files, so it needs the same
# --script-executable as gen above or exec_script hits the missing hermetic
# CPython. Install a wrapper at the official location that runs the gn we just
# bootstrapped with that flag.
mkdir -p buildtools/mac
printf '#!/bin/sh\nexec %q "$@" --script-executable=%q\n' "$SRC/out/Default/gn" "$_py3" > buildtools/mac/gn
chmod +x buildtools/mac/gn

echo "==> ninja"
ninja -C out/Default chrome chromedriver

# Test what was just built (D22, D23). WHY here: the context-menu and MV2
# install tests need an unlocked desktop, so sign-and-package.sh (which may run
# unattended) cannot run them, and running them by hand after each build got
# forgotten or postponed. A failing test fails the build script, before anyone
# signs the result. EUROPIUM_SKIP_TESTS=1 skips all three (e.g. a build on a
# machine with no desktop).
if [ "${EUROPIUM_SKIP_TESTS:-}" = 1 ]; then
  echo "==> Skipping the tests (EUROPIUM_SKIP_TESTS=1)"
else
  _app="$SRC/out/Default/Europium.app"
  "$HERE/scripts/smoke-test.sh" "$_app"
  # A build ends hours after it starts, often with the screen locked; locked,
  # the page never reaches the accessibility tree, so wait for an unlock.
  if python3 -I "$HERE/scripts/screen-locked.py"; then
    echo "==> Screen is locked; the context menu and MV2 install tests need the desktop. Waiting for an unlock..."
    while python3 -I "$HERE/scripts/screen-locked.py"; do sleep 30; done
    sleep 5   # let the desktop settle after the unlock
  fi
  # One retry: on 2026-12-19 the first run after the 159.0.8154.58 build lost
  # the browser window from the accessibility tree halfway through and the
  # very next run passed. A second failure is a real failure.
  if ! "$HERE/scripts/context-menu-test.sh" "$_app"; then
    echo "==> Context menu test failed once; running it again" >&2
    "$HERE/scripts/context-menu-test.sh" "$_app"
  fi
  # Installs the MV2 probe from a .crx through the install dialog and restarts
  # on that profile (D23). It drives the same accessibility API, so it gets the
  # same single retry.
  if ! "$HERE/scripts/mv2-install-test.sh" "$_app"; then
    echo "==> MV2 install test failed once; running it again" >&2
    "$HERE/scripts/mv2-install-test.sh" "$_app"
  fi
fi
echo "==> Done."
