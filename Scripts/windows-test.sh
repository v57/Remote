#!/bin/bash
# End-to-end check of the Windows host on the Windows VM (SwiftUI/Windows/scripts/vm): syncs and builds there, opens
# RemoteTestTargetWindows on the VM's desktop, shares it with RemoteHostWindows, drives it with remote-cli from this
# Mac and compares what the target logged. Exits non-zero on the first mismatch. (A paste right after a copy can
# find the clipboard still held by Windows 11's clipboard history, hence the wait between them.)
#   Scripts/windows-test.sh [--no-build]
set -euo pipefail
cd "$(dirname "$0")/.."
VM="${VM:-../SwiftUI/Windows/scripts/vm}"
EXE='C:\dev\Remote\.build\out\Products\Debug-windows-aarch64'
OUT="$(mktemp -d -t remote-windows-test)"
HOST_IP="$("$VM" ip)"

if [ "${1:-}" != "--no-build" ]; then
  echo "building on the VM and here"
  "$VM" sync-repo . Remote >/dev/null
  "$VM" ssh "Stop-Process -Name RemoteHostWindows,RemoteTestTargetWindows -Force -ErrorAction SilentlyContinue; cd C:\\dev\\Remote; \$env:V57_LOCAL=1; swift build 2>&1 | Select-String -Pattern 'error:|Build complete' | Select-Object -First 20" | tee "$OUT/build.log"
  grep -q "Build complete" "$OUT/build.log"
  V57_LOCAL=1 swift build --product remote-cli >/dev/null
fi

echo "starting the test target and the host"
"$VM" ssh "Stop-Process -Name RemoteHostWindows,RemoteTestTargetWindows -Force -ErrorAction SilentlyContinue; Start-Sleep 1
  & C:\\dev\\SwiftUI\\Windows\\scripts\\run-interactive.ps1 -Command $EXE\\RemoteTestTargetWindows.exe -Arguments 'C:\\dev\\remote-test-target.log' -NoWait
  & C:\\dev\\SwiftUI\\Windows\\scripts\\run-interactive.ps1 -Command cmd.exe -Arguments '/c $EXE\\RemoteHostWindows.exe --approve-all --window \"Remote Test Target\" > C:\\dev\\remote-host.log 2>&1' -TimeoutSeconds 3600 -NoWait
  Start-Sleep 3; Get-Content C:\\dev\\remote-host.log" >/dev/null

echo "driving it from this Mac"
.build/debug/remote-cli "$HOST_IP:47990" --timeout 30 --identity windows-test \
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
echo "ok: typing (layout keys and Unicode), ⌘ as Ctrl (copy, paste), clicks and the wheel; frame in $OUT/target.png"
