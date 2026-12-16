#!/bin/bash
# No device traffic, account access, or shared clipboard required.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/shortreel-check.XXXXXX")
trap 'rm -rf "$work"' EXIT
hid=ShortReel/Services/BluetoothHID
screen=ShortReel/Services/PhoneScreenCapture
for test in BluetoothHIDTransportTests BluetoothHIDReconnectTests; do
    xcrun clang -fobjc-arc -fblocks -Wno-nullability-completeness "Tests/$test.m" \
        "$hid/CBHIDSocket.m" "$hid/HIDControlSession.m" \
        -framework Foundation -framework CoreBluetooth -framework IOBluetooth -o "$work/$test"
    codesign --force --sign - --options runtime "$work/$test"
    "$work/$test"
done
swiftc -swift-version 6 "$screen/PhoneScreenSource.swift" "$screen/PhoneScreenAssociation.swift" \
    Tests/PhoneScreenAssociationTests.swift -o "$work/association"
"$work/association"
Tests/run-transactions.sh AndroidUSBTests PhonePreviewInputTests PhoneScreenCaptureTests
