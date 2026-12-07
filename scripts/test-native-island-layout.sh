#!/bin/zsh
set -euo pipefail

repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
shim_dir="$repo_dir/.build/SDKShim"
if [[ ! -d "$shim_dir" ]]; then
  echo "SDKShim missing; run ./scripts/build-local.sh first" >&2
  exit 2
fi

output="${TMPDIR:-/tmp}/notchharbor-island-layout-acceptance"
xcrun swiftc \
  -target "$(uname -m)-apple-macos27.3" \
  -I "$shim_dir" \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -Xfrontend -disable-availability-checking \
  -swift-version 5 \
  -D DEBUG -DENABLE_MACOS_NATIVE_ISLAND \
  -parse-as-library \
  "$repo_dir/boringNotch/components/Notch/ThinkingOrbsEngine.swift" \
  "$repo_dir/boringNotch/components/Notch/NativeIslandAttributes.swift" \
  "$repo_dir/NotchHarborIslandWidget/NotchHarborIslandWidget.swift" \
  "$repo_dir/scripts/test-native-island-layout.swift" \
  -framework SwiftUI -framework WidgetKit -framework ActivityKit -framework AppKit \
  -o "$output"

"$output"
