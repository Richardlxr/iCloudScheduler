#!/bin/bash
# Build and exercise the checkout without SwiftPM resolution or an installed app.
set -euo pipefail
cd "$(dirname "$0")/.."
framework="$PWD/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
if [[ ! -d "$framework/Sparkle.framework" ]]; then
    echo "Offline check requires the repository's cached Sparkle framework." >&2
    exit 1
fi
arch="$(uname -m)"
case "$arch" in
    arm64|x86_64) ;;
    *) echo "Unsupported Mac architecture: $arch" >&2; exit 1 ;;
esac

base=/private/tmp/agent-dev-cache/iCloudScheduler
mkdir -p "$base"
work="$(mktemp -d "$base/offline.XXXXXXXX")"
identity="$(stat -f '%d:%i' "$work")"
cleanup_offline_build() {
    if [[ -d "$work" && ! -L "$work" && "$(dirname "$work")" == "$base" &&
          "$(basename "$work")" =~ ^offline\.[A-Za-z0-9]{8}$ &&
          "$(stat -f '%d:%i' "$work")" == "$identity" ]]; then
        size="$(du -sk "$work" | awk '{print $1}')"
        rm -r -- "$work"
        echo "Removed isolated build and fixtures ($size KiB)."
    else
        echo "Scratch directory changed. Skipping cleanup." >&2
    fi
}
trap cleanup_offline_build EXIT

target="$arch-apple-macosx14.0"
swiftc -swift-version 5 -target "$target" -emit-library -static -emit-module -module-name SchedulerCore \
    -emit-module-path "$work/SchedulerCore.swiftmodule" Sources/SchedulerCore/*.swift -o "$work/libSchedulerCore.a"
swiftc -swift-version 5 -target "$target" -I "$work" -L "$work" -lSchedulerCore \
    Sources/SchedulerChecks/*.swift -o "$work/SchedulerChecks"
swiftc -swift-version 5 -target "$target" -I "$work" -L "$work" -lSchedulerCore \
    -F "$framework" -Xlinker -rpath -Xlinker "$framework" Sources/SchedulerApp/*.swift -o "$work/iCloudScheduler"
(
    cd "$work"
    ./SchedulerChecks
    ./iCloudScheduler --self-check
    ./iCloudScheduler --workflow-check
    ./iCloudScheduler --interface-check --snapshots
)
