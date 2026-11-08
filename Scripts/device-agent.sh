#!/bin/sh
# Builds remote-cli's device agent (Device/RemoteDevice.xcodeproj: an XCUITest bundle and its host app) for iPhones
# and iPads, and remembers its .xctestrun for `remote-cli --ios <device> start`.
#
#   Scripts/device-agent.sh            build into $REMOTE_DEVICE_BUILD (default Device/build)
#
# Signing is automatic (team AUCR797TMH, -allowProvisioningUpdates); the device must be registered with the team.
set -eu
cd "$(dirname "$0")/.."
DERIVED=${REMOTE_DEVICE_BUILD:-Device/build}
xcodebuild build-for-testing -project Device/RemoteDevice.xcodeproj -scheme RemoteDeviceAgent \
  -destination generic/platform=iOS -derivedDataPath "$DERIVED" -allowProvisioningUpdates -quiet
RUN=$(ls -t "$DERIVED"/Build/Products/RemoteDeviceAgent_iphoneos*.xctestrun | head -1)
case $RUN in /*) ;; *) RUN=$PWD/$RUN ;; esac
STATE="$HOME/Library/Application Support/dev.v57.remote.cli/devices"
mkdir -p "$STATE"
printf '%s\n' "$RUN" > "$STATE/agent.xctestrun.path"
echo "built $RUN"
