#!/usr/bin/env bash
# Europium: install an MV2 extension from a .crx, the way a person does, and
# check that it still works after the browser restarts.
#
# smoke-test.sh loads the MV2 probe with --load-extension, which installs
# nothing: the extension lives only for that run. People install uBlock Origin
# and the like from a .crx into their profile, and every upgrade starts the
# new build on that profile. This tests that path:
#   1. packs test/mv2-probe into a .crx with the built app (--pack-extension);
#   2. opens it from a local http server in a windowed browser with a fresh
#      profile and the ungoogled flag extension-mime-request-handling=
#      always-prompt-for-install, the flag ungoogled-chromium users turn on to
#      install extensions from files;
#   3. presses "Add extension" in the install dialog
#      (test/crx-install-confirm.swift) and waits for the probe's background page;
#   4. quits the browser and checks the profile: the probe is recorded as a
#      normal install (location 1, kInternal, as for a dropped or downloaded
#      .crx), as MV2, and with no disable reasons;
#   5. runs smoke-test.sh --profile on that profile: a headless restart in
#      which the probe, now loaded only from the profile, must have its
#      background page running and must block its request.
#
# Like context-menu-test.sh this needs a logged-in, unlocked desktop and
# Accessibility permission for the app that runs this terminal: a browser
# window opens for a few seconds and takes the focus.
#
# Usage:
#   scripts/mv2-install-test.sh [path/to/Europium.app]     # default: the build output
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:-${EUROPIUM_CLONE:-$HERE/ungoogled-chromium-macos}/build/src/out/Default/Europium.app}"
BIN="$APP/Contents/MacOS/Europium"
[ -x "$BIN" ] || { echo "error: $BIN not found" >&2; exit 1; }
PROBE_NAME="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "$HERE/test/mv2-probe/manifest.json")"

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
  echo "MV2 install test FAILED: $*" >&2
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

echo "==> MV2 install test: $APP"
swiftc -O "$HERE/test/crx-install-confirm.swift" -o "$WORK/crx-install-confirm"

# 1. Pack a copy: --pack-extension writes the .crx and a new key next to the
# source folder. It runs in its own throwaway profile, so it cannot touch a
# real one, prints its result and exits without a window.
mkdir -p "$WORK/www"
cp -R "$HERE/test/mv2-probe" "$WORK/mv2-probe"
"$BIN" --pack-extension="$WORK/mv2-probe" --user-data-dir="$WORK/pack-profile" \
  --use-mock-keychain --no-first-run >"$WORK/pack.log" 2>&1 || true
[ -s "$WORK/mv2-probe.crx" ] || { cat "$WORK/pack.log" >&2; fail "--pack-extension did not produce a .crx"; }
mv "$WORK/mv2-probe.crx" "$WORK/www/"
echo "    packed test/mv2-probe into a .crx"

# 2. The browser treats a download as an extension only when it is served
# with the .crx MIME type, which Python's server does not know by default.
python3 -c '
import functools, http.server, sys
class Quiet(http.server.SimpleHTTPRequestHandler):
    extensions_map = {**http.server.SimpleHTTPRequestHandler.extensions_map,
                      ".crx": "application/x-chrome-extension"}
    def log_message(self, *args): pass
handler = functools.partial(Quiet, directory=sys.argv[1])
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
open(sys.argv[2], "w").write(str(server.server_address[1]))
server.serve_forever()
' "$WORK/www" "$WORK/web.port" &
WEB_PID=$!
wait_for 10 "the local web server" test -s "$WORK/web.port"

PROFILE="$WORK/profile"
# --use-mock-keychain keeps the app out of the login keychain, which would
# otherwise ask for the Mac password because every build is signed afresh.
"$BIN" --user-data-dir="$PROFILE" --use-mock-keychain --no-first-run --no-default-browser-check \
  --remote-debugging-port=0 --extension-mime-request-handling=always-prompt-for-install \
  "http://127.0.0.1:$(cat "$WORK/web.port")/mv2-probe.crx" >"$WORK/app.log" 2>&1 &
APP_PID=$!

# 3.
"$WORK/crx-install-confirm" "$APP_PID" "$PROBE_NAME" || fail "could not accept the install dialog"

wait_for 30 "the debugging port" test -s "$PROFILE/DevToolsActivePort"
CDP="http://127.0.0.1:$(head -1 "$PROFILE/DevToolsActivePort")"
has_background_page() {
  curl -fsS --connect-timeout 2 --max-time 5 "$CDP/json/list" 2>/dev/null | python3 -c '
import json, sys
sys.exit(0 if any(t["type"] == "background_page" and t["title"] == sys.argv[1]
                  for t in json.load(sys.stdin)) else 1)' "$PROBE_NAME" 2>/dev/null
}
wait_for 20 "the installed probe's background page" has_background_page
echo "    installed from the .crx; background page is running"

# 4. Quit the way the system does at logout. The browser writes its profile
# on the way out; the check below and the restart read it.
kill -TERM "$APP_PID"
for _ in $(seq 1 80); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 0.25; done
kill -0 "$APP_PID" 2>/dev/null && fail "the app was still running 20s after SIGTERM"
wait "$APP_PID" 2>/dev/null || true
APP_PID=""

# On macOS the extension records sit in "Secure Preferences"; look in both
# files so a move to "Preferences" does not break the check.
python3 -c '
import json, os, sys
profile, name = sys.argv[1], sys.argv[2]
found = []
for f in ("Secure Preferences", "Preferences"):
    path = os.path.join(profile, "Default", f)
    if not os.path.exists(path):
        continue
    settings = json.load(open(path)).get("extensions", {}).get("settings", {})
    found += [(i, s) for i, s in settings.items() if s.get("manifest", {}).get("name") == name]
if len(found) != 1:
    sys.exit(f"expected one record of {name!r} in the profile, found {len(found)}")
ext_id, s = found[0]
location = s.get("location")
version = s["manifest"].get("manifest_version")
reasons = s.get("disable_reasons")
problems = []
if location != 1:
    problems.append(f"location is {location}, expected 1 (kInternal, a normal install)")
if version != 2:
    problems.append(f"manifest_version is {version}, expected 2")
if reasons:
    problems.append(f"it has disable reasons {reasons}")
if problems:
    sys.exit(f"{ext_id}: " + "; ".join(problems))
print(f"    profile records {ext_id}: location 1 (kInternal), MV2, enabled")
' "$PROFILE" "$PROBE_NAME" || fail "the profile does not record the probe as an enabled MV2 install"

# 5.
echo "    restarting on the same profile:"
"$HERE/scripts/smoke-test.sh" --profile "$PROFILE" "$APP" || fail "the installed probe did not work after a restart"

echo "==> MV2 install test passed."
