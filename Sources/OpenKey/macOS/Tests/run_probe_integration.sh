#!/bin/bash
# End-to-end check of the permission health probe against real macOS TCC.
#
# Writes to the system TCC database, so it needs sudo and SIP disabled.
# Meant for disposable CI machines (GitHub-hosted macOS runners); do NOT run
# it on your own Mac.
#
# Scenarios:
#   1. no permission        -> probe must report "broken"
#   2. permission granted   -> probe must report "healthy"
#   3. stale permission     -> app re-signed after the grant (what a macOS /
#                              OpenKey update does): the grant still exists in
#                              Settings but no longer matches -> "broken"
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../ModernKey"
WORK="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/openkey-probe-it"
APP="$WORK/ProbeHarness.app"
BID="com.openkey.probeharness"
DB="/Library/Application Support/com.apple.TCC/TCC.db"

rm -rf "$WORK"
mkdir -p "$APP/Contents/MacOS"

echo "== environment"
sw_vers
csrutil status || true

build_app() {
    local variant="$1"
    # embed the variant so each build has different bytes (and a different cdhash)
    printf 'variant %s' "$variant" > "$WORK/variant.txt"
    clang -fobjc-arc -fmodules -mmacosx-version-min=10.14 -Wno-deprecated-declarations \
        -I"$SRC" \
        "$SRC/OpenKeyManager.m" "$HERE/TestStubs.m" "$HERE/ProbeHarness.m" \
        -framework Cocoa -framework Carbon -framework IOKit \
        -Wl,-sectcreate,__TEXT,__probe_variant,"$WORK/variant.txt" \
        -o "$APP/Contents/MacOS/ProbeHarness"
    cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BID</string>
  <key>CFBundleExecutable</key><string>ProbeHarness</string>
  <key>CFBundleName</key><string>ProbeHarness</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
    codesign --force --sign - --identifier "$BID" "$APP"
    echo "built variant $variant, cdhash $(codesign -dvvv "$APP" 2>&1 | sed -n 's/^CDHash=//p')"
}

restart_tccd() {
    sudo pkill -9 tccd || true
    pkill -9 tccd || true
    sleep 2
}

tcc_revoke() {
    sudo sqlite3 "$DB" "DELETE FROM access WHERE client='$BID';"
    restart_tccd
}

tcc_grant_current_signature() {
    # ad-hoc signatures print it as "# designated => cdhash H\"...\""
    codesign -d -r- "$APP" 2>&1 | sed -n 's/^#* *designated => //p' > "$WORK/req.txt"
    echo "requirement: $(cat "$WORK/req.txt")"
    csreq -r "$WORK/req.txt" -b "$WORK/req.bin"
    local hex
    hex="$(xxd -p "$WORK/req.bin" | tr -d '\n')"
    for service in kTCCServiceAccessibility kTCCServicePostEvent; do
        sudo sqlite3 "$DB" "DELETE FROM access WHERE service='$service' AND client='$BID';
            INSERT INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags)
            VALUES ('$service', '$BID', 0, 2, 4, 1, X'$hex', 0);"
    done
    restart_tccd
}

FAILED=0
run_case() {
    local name="$1" expected="$2"
    rm -f "$WORK/result.txt"
    # launched through LaunchServices so TCC treats it as its own app;
    # `open -W` can't track it on CI, so wait for the result file instead
    open -n "$APP" --args --out "$WORK/result.txt"
    for _ in $(seq 1 100); do
        [ -s "$WORK/result.txt" ] && break
        sleep 0.2
    done
    local result
    result="$(cat "$WORK/result.txt" 2>/dev/null || echo "no result")"
    if [[ "$result" == *"probe=$expected"* ]]; then
        echo "ok   $name: $result"
    else
        echo "FAIL $name: expected probe=$expected, got: $result"
        FAILED=1
    fi
}

echo "== scenario 1: no permission"
build_app 1
tcc_revoke
run_case "no permission" broken

echo "== scenario 2: permission granted"
tcc_grant_current_signature
sudo sqlite3 "$DB" "SELECT service, client, auth_value FROM access WHERE client='$BID';"
run_case "permission granted" healthy

echo "== scenario 3: stale permission (app re-signed after grant)"
build_app 2   # new binary -> new cdhash; the old grant stays in TCC.db
sudo sqlite3 "$DB" "SELECT service, client, auth_value FROM access WHERE client='$BID';"
run_case "stale permission" broken

echo "== scenario 4: repaired (fresh grant for the new signature)"
tcc_grant_current_signature
run_case "re-granted" healthy

tcc_revoke
exit $FAILED
