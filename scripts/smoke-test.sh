#!/usr/bin/env bash
# Europium: start the built app and check that it actually works.
#
# The build checks only look at the binary (version string, strings, source).
# A build that crashes on launch, or one where Manifest V2 extensions quietly
# stopped working, would pass all of them. This starts the app headless with a
# throwaway profile (no window, nothing touches a real profile) and checks:
#   1. it starts and reports the expected version;
#   2. the GPU process is running;
#   3. the MV2 probe extension's background page is running;
#   4. a page loads and runs script, and the probe's blocking webRequest
#      listener cancels the one request it should (test/smoke/index.html).
#
# With --profile, the app starts with that existing profile instead of a fresh
# one and the probe is not loaded from the command line: it must already be
# installed in the profile. mv2-install-test.sh uses this to check that an MV2
# extension installed from a .crx still works after a restart.
#
# Usage:
#   scripts/smoke-test.sh [--profile DIR] [path/to/Europium.app]   # default app: the build output
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE=""
if [ "${1:-}" = --profile ]; then
  [ -d "${2:-}" ] || { echo "error: --profile needs an existing profile directory" >&2; exit 1; }
  PROFILE="$2"; shift 2
fi
APP="${1:-${EUROPIUM_CLONE:-$HERE/ungoogled-chromium-macos}/build/src/out/Default/Europium.app}"
BIN="$APP/Contents/MacOS/Europium"
[ -x "$BIN" ] || { echo "error: $BIN not found" >&2; exit 1; }
WANT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"

WORK="$(mktemp -d)"
APP_PID=""; WEB_PID=""
cleanup() {
  [ -z "$APP_PID" ] || kill "$APP_PID" 2>/dev/null || true
  [ -z "$WEB_PID" ] || kill "$WEB_PID" 2>/dev/null || true
  wait 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
  echo "smoke test FAILED: $*" >&2
  if [ -s "$WORK/app.log" ]; then echo "--- last lines of the app log:" >&2; tail -20 "$WORK/app.log" >&2; fi
  exit 1
}

# wait_for <seconds> <description> <command...>: poll until the command succeeds.
wait_for() {
  local secs="$1" what="$2"; shift 2
  for _ in $(seq 1 $((secs * 4))); do
    "$@" && return 0
    [ -z "$APP_PID" ] || kill -0 "$APP_PID" 2>/dev/null || fail "the app exited while waiting for $what"
    sleep 0.25
  done
  fail "timed out after ${secs}s waiting for $what"
}

echo "==> Smoke test: $APP ($WANT)"
if [ -n "$PROFILE" ]; then
  echo "    using the existing profile $PROFILE; the MV2 probe must already be installed there"
  LOAD_PROBE=()
  # A DevToolsActivePort left by the profile's last run would name a dead port.
  rm -f "$PROFILE/DevToolsActivePort"
else
  PROFILE="$WORK/profile"
  LOAD_PROBE=(--load-extension="$HERE/test/mv2-probe")
fi

# The page must come from http://, because webRequest does not see file://.
# Port 0 lets the OS pick a free port; the server writes it to a file.
python3 -c '
import functools, http.server, sys
class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args): pass
handler = functools.partial(Quiet, directory=sys.argv[1])
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
open(sys.argv[2], "w").write(str(server.server_address[1]))
server.serve_forever()
' "$HERE/test/smoke" "$WORK/web.port" &
WEB_PID=$!
wait_for 10 "the local web server" test -s "$WORK/web.port"
PAGE="http://127.0.0.1:$(cat "$WORK/web.port")/index.html"

# --use-mock-keychain keeps the app out of the login keychain. Without it the
# app asks for "Europium Safe Storage", and since every build is signed afresh
# macOS asks for the Mac password before handing it over.
# (The ${a[@]+...} form keeps bash 3.2 from calling an empty array unbound.)
"$BIN" --headless=new --user-data-dir="$PROFILE" --remote-debugging-port=0 \
  --use-mock-keychain --no-first-run ${LOAD_PROBE[@]+"${LOAD_PROBE[@]}"} about:blank >"$WORK/app.log" 2>&1 &
APP_PID=$!
wait_for 30 "the debugging port" test -s "$PROFILE/DevToolsActivePort"
CDP="http://127.0.0.1:$(head -1 "$PROFILE/DevToolsActivePort")"

# Every request to the browser is time-limited: a browser that opens its
# debugging port and then hangs must fail the test, not stall a release run.
cdp() { curl -fsS --connect-timeout 2 --max-time 5 "$@"; }

# targets: one "type<TAB>title" line per debugging target.
targets() {
  cdp "$CDP/json/list" 2>/dev/null | python3 -c '
import json, sys
for t in json.load(sys.stdin):
    print(t["type"] + "\t" + t["title"])' 2>/dev/null
}
has_target() { targets | grep -qF "$1"; }

got="$(cdp "$CDP/json/version" | python3 -c 'import json,sys; print(json.load(sys.stdin)["Browser"])')"
[ "$got" = "Chrome/$WANT" ] || fail "the running browser reports '$got', expected 'Chrome/$WANT'"
echo "    started, reports $got"

gpu_running() { pgrep -P "$APP_PID" -f -- '--type=gpu-process' >/dev/null; }
wait_for 15 "the GPU process" gpu_running
echo "    GPU process is running"

wait_for 20 "the MV2 probe's background page" has_target "$(printf 'background_page\tMV2 Probe')"
echo "    MV2 extension loaded, background page is running"

cdp -X PUT "$CDP/json/new?$PAGE" >/dev/null || fail "could not open $PAGE"
page_done() { targets | grep -F "$(printf 'page\tsmoke: ')" | grep -qv 'smoke: running'; }
wait_for 20 "the test page to finish" page_done
title="$(targets | sed -n 's/^page	\(smoke: .*\)$/\1/p' | head -1)"
[ "$title" = "smoke: blockme=blocked allowed=loaded" ] \
  || fail "the test page reports '$title', expected 'smoke: blockme=blocked allowed=loaded'"
echo "    page loaded and ran script; MV2 blocking webRequest works"

kill -0 "$APP_PID" 2>/dev/null || fail "the app exited before the end of the test"
echo "==> Smoke test passed."
