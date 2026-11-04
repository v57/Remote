#!/bin/bash
# End-to-end check of the Windows host and viewer on the Windows VM (SwiftUI/Windows/scripts/vm): syncs and builds there, opens
# RemoteTestTargetWindows on the VM's desktop, shares it with RemoteHostWindows, drives it with remote-cli from this
# Mac and compares what the target logged. Exits non-zero on the first mismatch. (A paste right after a copy can
# find the clipboard still held by Windows 11's clipboard history, hence the wait between them.)
# Then the viewer: this Mac shares its test pattern (no user content) on port 47992, RemoteViewerWindows on the VM
# shows it maximized, real input on the VM's desktop goes into it, and the Mac host's log must show that input.
#   Scripts/windows-test.sh [--no-build]
# REMOTE_CLI and REMOTE_APP name a remote-cli and a Debug Remote.app built elsewhere (default: this checkout's
# .build/debug/remote-cli, built here, and build/Build/Products/Debug/Remote.app).
set -euo pipefail
cd "$(dirname "$0")/.."
VM="${VM:-../SwiftUI/Windows/scripts/vm}"
EXE='C:\dev\Remote\.build\out\Products\Debug-windows-aarch64'
OUT="$(mktemp -d -t remote-windows-test)"
HOST_IP="$("$VM" ip)"
CLI="${REMOTE_CLI:-.build/debug/remote-cli}"

if [ "${1:-}" != "--no-build" ]; then
  echo "building on the VM and here"
  "$VM" sync-repo . Remote >/dev/null
  "$VM" ssh "Stop-Process -Name RemoteHostWindows,RemoteTestTargetWindows -Force -ErrorAction SilentlyContinue; cd C:\\dev\\Remote; \$env:V57_LOCAL=1; swift build 2>&1 | Select-String -Pattern 'error:|Build complete' | Select-Object -First 20" | tee "$OUT/build.log"
  grep -q "Build complete" "$OUT/build.log"
  [ -n "${REMOTE_CLI:-}" ] || V57_LOCAL=1 swift build --product remote-cli >/dev/null
fi

echo "starting the test target and the host"
# The host's console is headless: a console window opened over the target's middle and took the first click and the
# typing before the host brought the target forward.
"$VM" ssh "Stop-Process -Name RemoteHostWindows,RemoteTestTargetWindows -Force -ErrorAction SilentlyContinue; Start-Sleep 1
  & C:\\dev\\SwiftUI\\Windows\\scripts\\run-interactive.ps1 -Command $EXE\\RemoteTestTargetWindows.exe -Arguments 'C:\\dev\\remote-test-target.log' -NoWait
  & C:\\dev\\SwiftUI\\Windows\\scripts\\run-interactive.ps1 -Command conhost.exe -Arguments '--headless cmd /c $EXE\\RemoteHostWindows.exe --approve-all --window \"Remote Test Target\" > C:\\dev\\remote-host.log 2>&1' -TimeoutSeconds 3600 -NoWait
  Start-Sleep 3; Get-Content C:\\dev\\remote-host.log" >/dev/null

echo "driving it from this Mac"
"$CLI" "$HOST_IP:47990" --timeout 30 --identity windows-test --trust-new-host \
  "wait 1" "click 0.5 0.5" "type \"Hello, Привет! ✓ Straße — 中文 😀\"" "key return" "type abc" "key home cmd shift" "key c cmd" "wait 0.3" \
  "key end cmd" "key return" "key v cmd" "rightclick 0.75 0.75" "key escape" "scroll -3" "wait 1.5" \
  "screenshot $OUT/target.png"

"$VM" ssh "[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-Content -Encoding UTF8 C:\\dev\\remote-test-target.log" \
  | tr -d '\r' > "$OUT/target.log"
"$VM" ssh "Stop-Process -Name RemoteHostWindows,RemoteTestTargetWindows -Force -ErrorAction SilentlyContinue"

fail() { echo "FAIL: $1 (logs in $OUT)"; exit 1; }
expected='Hello, Привет! ✓ Straße — 中文 😀\nabc\nHello, Привет! ✓ Straße — 中文 😀\nabc'
[ "$(grep '^text ' "$OUT/target.log" | tail -1)" = "text $expected" ] || fail "typed text: $(grep '^text ' "$OUT/target.log" | tail -1)"
grep -q '^click ' "$OUT/target.log" || fail "no click"
grep -q '^rightclick ' "$OUT/target.log" || fail "no right click"
grep -q '^wheel -' "$OUT/target.log" || fail "no wheel"
echo "ok host: typing (layout keys and Unicode), ⌘ as Ctrl (copy, paste), clicks and the wheel; frame in $OUT/target.png"

echo "viewer: sharing this Mac's test pattern on 47992"
APP="${REMOTE_APP:-build/Build/Products/Debug/Remote.app}"
[ -d "$APP" ] || fail "build Remote.app first (xcodebuild … -derivedDataPath build build)"
pkill -f "Remote -RemoteShare test -RemoteAutoApprove YES -RemotePort 47992" || true
open -g -n --env REMOTE_DEBUG=1 --stdout "$OUT/mac-host.log" --stderr "$OUT/mac-host.log" "$APP" \
  --args -RemoteShare test -RemoteAutoApprove YES -RemotePort 47992 -ApplePersistenceIgnoreState YES
trap 'pkill -f "Remote -RemoteShare test -RemoteAutoApprove YES -RemotePort 47992" || true' EXIT
sleep 3
MAC_IP="$(ifconfig bridge100 | awk '/inet /{print $2; exit}')"
"$VM" ssh "Stop-Process -Name RemoteViewerWindows -Force -ErrorAction SilentlyContinue
  & C:\\dev\\SwiftUI\\Windows\\scripts\\run-interactive.ps1 -Command cmd.exe -Arguments '/c set REMOTE_DEBUG=1&& $EXE\\RemoteViewerWindows.exe $MAC_IP:47992 --maximized --trust-new-host > C:\\dev\\remote-viewer.log 2>&1' -TimeoutSeconds 3600 -NoWait
  Start-Sleep 6" >/dev/null
# The middle of the screen is in the maximized viewer's picture.
"$VM" steps "click:900,560; wait:300; scroll:900,560,2; text:ok✓; keys:^c" >/dev/null
sleep 1
"$VM" ssh "Get-Content C:\\dev\\remote-viewer.log" | tr -d '\r' > "$OUT/viewer.log"
"$VM" ssh "Stop-Process -Name RemoteViewerWindows -Force -ErrorAction SilentlyContinue"
grep -q "Remote: streaming" "$OUT/viewer.log" || fail "the viewer didn't stream"
grep -Eq "\] [1-9][0-9]* fps" "$OUT/viewer.log" || fail "the viewer decoded no frames"
grep -q "pointerButton(RemoteCore.MouseButton.left, down: true" "$OUT/mac-host.log" || fail "no click reached the Mac"
grep -q "scroll(dx: 0.0, dy: -2.0" "$OUT/mac-host.log" || fail "no wheel reached the Mac"
grep -q "key(usage: 18, down: true" "$OUT/mac-host.log" || fail "no o key reached the Mac"
grep -q 'text("✓")' "$OUT/mac-host.log" || fail "no ✓ reached the Mac"
grep -q "key(usage: 6, down: true, modifiers: RemoteCore.KeyModifiers(rawValue: 8))" "$OUT/mac-host.log" \
  || fail "Ctrl+C didn't reach the Mac as ⌘C"
echo "ok viewer: $(grep -Eo '[0-9]+ fps [0-9]+ kbps rtt [0-9.]+ ms' "$OUT/viewer.log" | tail -1), click, wheel, keys, text and ⌘C reached the Mac"
