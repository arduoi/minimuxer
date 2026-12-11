#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDEVICE="$ROOT/DeviceGateway/idevice-source"
SIDESTORE_ROOT="$(cd "$ROOT/../.." && pwd)"
TIMING_TOOL="$SIDESTORE_ROOT/scripts/ci/timed-stage.sh"
BUILD_TARGET="macos-ci-check"

case "${1:-}" in
    "") ;;
    --ios-device-only) BUILD_TARGET="ios-device-xcframework" ;;
    *)
        echo "Usage: $0 [--ios-device-only]" >&2
        exit 2
        ;;
esac

run_timed_stage() {
    local name="$1"
    shift
    if [[ -f "$TIMING_TOOL" ]]; then
        bash "$TIMING_TOOL" "$name" "$@"
    else
        "$@"
    fi
}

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

echo "Building idevice source at $ACTUAL_REV with target $BUILD_TARGET"
if [[ "$BUILD_TARGET" == "ios-device-xcframework" ]]; then
    (
        cd "$IDEVICE"
        run_timed_stage "iDevice Rust iOS arm64 compile" just build-ffi-ios-device
        run_timed_stage "iDevice iOS arm64 XCFramework assembly" just package-ios-device-xcframework
    )
else
    (
        cd "$IDEVICE"
        run_timed_stage "iDevice full multi-platform validation and XCFramework build" just "$BUILD_TARGET"
    )
fi

if [[ ! -d "$IDEVICE/swift/IDevice.xcframework" ]]; then
    echo "ERROR: source build did not produce swift/IDevice.xcframework" >&2
    exit 1
fi
