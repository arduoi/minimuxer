#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDEVICE="$ROOT/DeviceGateway/idevice-source"
git -C "$ROOT" submodule update --init --recursive DeviceGateway/idevice-source
EXPECTED_REV="$(git -C "$ROOT" ls-files --stage -- DeviceGateway/idevice-source | awk '$1 == "160000" { print $2 }')"

if [[ -z "$EXPECTED_REV" ]]; then
    echo "ERROR: DeviceGateway/idevice-source is not pinned in the Minimuxer index" >&2
    exit 1
fi
if [[ ! -f "$IDEVICE/justfile" ]]; then
    echo "ERROR: pinned idevice submodule is missing or not initialized: $IDEVICE" >&2
    exit 1
fi
ACTUAL_REV="$(git -C "$IDEVICE" rev-parse HEAD)"
if [[ "$ACTUAL_REV" != "$EXPECTED_REV" ]]; then
    echo "ERROR: idevice checkout $ACTUAL_REV does not match pinned gitlink $EXPECTED_REV" >&2
    exit 1
fi
if ! command -v just >/dev/null 2>&1; then
    echo "ERROR: 'just' is required to build the pinned idevice XCFramework" >&2
    exit 1
fi

echo "Building idevice source at $ACTUAL_REV"
(
    cd "$IDEVICE"
    just macos-ci-check
)

if [[ ! -d "$IDEVICE/swift/IDevice.xcframework" ]]; then
    echo "ERROR: source build did not produce swift/IDevice.xcframework" >&2
    exit 1
fi
