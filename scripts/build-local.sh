#!/bin/zsh
set -euo pipefail

repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="${NOTCH_HARBOR_BUILD_DIR:-$repo_dir/.build}"
package_dir="${NOTCH_HARBOR_PACKAGES_DIR:-$build_dir/swift-packages}"
package_cache_dir="$build_dir/swiftpm-cache"
sign_identity="${NOTCH_HARBOR_SIGNING_IDENTITY:-}"
if [[ -z "$sign_identity" ]]; then
  sign_identity="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1)"
  sign_identity="${sign_identity:--}"
fi
folia_source="$repo_dir/THIRD_PARTY/Folia"
folia_deps="$build_dir/folia"

mkdir -p "$folia_deps" "$package_cache_dir"
cp "$folia_source/package.json" "$folia_source/package-lock.json" "$folia_deps/"
(cd "$folia_deps" && npm ci --prefer-offline --no-audit --no-fund)

skip_updates_flag=()
if [[ -f "$package_dir/checkouts/swift-syntax/Package.swift" && -f "$package_dir/checkouts/Sparkle/Package.swift" ]]; then
  skip_updates_flag=(-skipPackageUpdates)
fi

# Xcode 27 ships the Metal compiler as an optional component. When it is not
# installed, build the Swift app against the checked-in metallib instead of
# failing the whole build on the .metal source.
metal_exclusion=()
metal_toolchain_ready=1
# `metal -v` only proves the driver stub is on PATH; the compiler component is a
# separate Xcode download. Probe the *toolchain* binary xcodebuild actually
# invokes (xcrun may resolve to a downloaded toolchain that xcodebuild ignores).
metal_probe_dir="$build_dir/metal-probe"
mkdir -p "$metal_probe_dir"
printf '#include <metal_stdlib>\nusing namespace metal;\nkernel void notch_probe() {}\n' > "$metal_probe_dir/probe.metal"
metal_driver="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/bin/metal"
if [[ ! -x "$metal_driver" ]] || ! "$metal_driver" -c "$metal_probe_dir/probe.metal" -o "$metal_probe_dir/probe.air" >/dev/null 2>&1; then
  metal_toolchain_ready=0
  metal_exclusion=("EXCLUDED_SOURCE_FILE_NAMES=NotchOpticalSurface.metal")
fi

# 检测 macOS 27.3 ActivityKit / WidgetKit 接口，生成编译期 SDKShim
sdk_path="$(xcrun --sdk macosx --show-sdk-path)"
shim_dir="$build_dir/SDKShim"
native_island_requested="${NOTCH_HARBOR_NATIVE_ISLAND:-1}"
native_island_ready=0
xcconfig_args=()

if [[ "$native_island_requested" == "1" ]] \
   && [[ -f "$sdk_path/System/Library/Frameworks/ActivityKit.framework/Modules/ActivityKit.swiftmodule/arm64e-apple-macos.swiftinterface" ]] \
   && [[ -f "$sdk_path/System/Library/Frameworks/WidgetKit.framework/Modules/WidgetKit.swiftmodule/arm64e-apple-macos.swiftinterface" ]]; then
  rm -rf "$shim_dir"
  mkdir -p "$shim_dir"
  for fw in ActivityKit WidgetKit; do
    mod="$sdk_path/System/Library/Frameworks/$fw.framework/Modules/$fw.swiftmodule"
    mkdir -p "$shim_dir/$fw.swiftmodule"
    for iface in arm64e-apple-macos x86_64-apple-macos; do
      if [[ -f "$mod/${iface}.swiftinterface" ]]; then
        grep -v '^@available(macOS, unavailable' "$mod/${iface}.swiftinterface" \
          > "$shim_dir/$fw.swiftmodule/${iface}.swiftinterface"
        cp "$mod/${iface}.swiftdoc" "$shim_dir/$fw.swiftmodule/" 2>/dev/null || true
      fi
    done
  done

  native_xcconfig="$build_dir/NativeIsland.xcconfig"
  cat > "$native_xcconfig" <<EOF
SWIFT_INCLUDE_PATHS = \$(inherited) $shim_dir
SWIFT_ACTIVE_COMPILATION_CONDITIONS = \$(inherited) ENABLE_MACOS_NATIVE_ISLAND
OTHER_SWIFT_FLAGS = \$(inherited) -Xfrontend -disable-availability-checking
OTHER_LDFLAGS = \$(inherited) -weak_framework ActivityKit -weak_framework AppIntents
EOF
  xcconfig_args=(-xcconfig "$native_xcconfig")
  native_island_ready=1
fi

arch_args=()
if [[ "${NOTCH_HARBOR_UNIVERSAL:-0}" != "1" ]]; then
  arch_args=("ARCHS=$(uname -m)" "ONLY_ACTIVE_ARCH=YES")
fi

xcodebuild -project "$repo_dir/NotchHarbor.xcodeproj" -scheme NotchHarbor \
  -configuration Release -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$build_dir/xcode" -clonedSourcePackagesDirPath "$package_dir" \
  -packageCachePath "$package_cache_dir" \
  -onlyUsePackageVersionsFromResolvedFile "${skip_updates_flag[@]}" \
  "${arch_args[@]}" \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO \
  "${xcconfig_args[@]}" \
  "${metal_exclusion[@]}" \
  build

app="$build_dir/xcode/Build/Products/Release/Notch Harbor.app"
resources="$app/Contents/Resources"
# Antigravity quota now prefers the native local Language Server & agy CLI;
# skip bundling the 46 MB universal CodexBarCLI unless explicitly requested.
rm -f "$app/Contents/Helpers/CodexBarCLI"
codexbar_cli="${NOTCH_HARBOR_CODEXBAR_CLI:-/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI}"
if [[ "${NOTCH_HARBOR_BUNDLE_CODEXBAR_CLI:-0}" == "1" && -x "$codexbar_cli" ]]; then
  mkdir -p "$app/Contents/Helpers"
  install -m 755 "$codexbar_cli" "$app/Contents/Helpers/CodexBarCLI"
  cp "$repo_dir/THIRD_PARTY/CodexBar/LICENSE" "$resources/CodexBar-LICENSE"
  codesign --force --sign "$sign_identity" --timestamp=none "$app/Contents/Helpers/CodexBarCLI"
fi
if (( ! metal_toolchain_ready )); then
  cp "$repo_dir/boringNotch/metal/default.metallib" "$resources/default.metallib"
fi
helper="$app/Contents/XPCServices/BoringNotchXPCHelper.xpc"
plutil -replace CFBundleName -string 'Notch Harbor Helper' "$helper/Contents/Info.plist"

node "$repo_dir/scripts/build-folia-rail.mjs" "$folia_source" "$folia_deps" "$resources/FoliaRail.html"
# Desktop lyrics fall back seamlessly to built-in PingFang SC / Songti SC;
# skip bundling the 41 MB Noto TTF pair unless explicitly requested.
rm -f "$resources/NotoSansSC.ttf" "$resources/NotoSerifSC.ttf"
if [[ "${NOTCH_HARBOR_BUNDLE_NOTO_FONTS:-0}" == "1" ]]; then
  cp "$repo_dir/THIRD_PARTY/NotoFonts/NotoSansSC.ttf" "$repo_dir/THIRD_PARTY/NotoFonts/NotoSerifSC.ttf" "$resources/"
fi
cp "$repo_dir/LICENSE" "$repo_dir/THIRD_PARTY_LICENSES" "$resources/"
for component in AgentNotch Folia Lucide Maccy Pow PowerFlow Shima SiriGlass apple-ble SimpleIcons LobeIcons ColorThiefSwift NotoFonts; do
  destination="$resources/ThirdParty/$component"
  mkdir -p "$destination"
  for file in LICENSE NOTICE.md UPSTREAM_NOTICE CONTRIBUTORS.md OFL-Serif.txt; do
    source="$repo_dir/THIRD_PARTY/$component/$file"
    if [[ -f "$source" ]]; then cp -f "$source" "$destination/"; fi
  done
done
for package in react react-dom scheduler framer-motion motion-dom motion-utils tslib @chenglou/pretext; do
  notice="$folia_deps/node_modules/$package/LICENSE"
  if [[ -f "$notice" ]]; then
    cp "$notice" "$resources/ThirdParty/Folia/${package//\//-}.LICENSE"
  fi
done

widget_appex="$app/Contents/PlugIns/NotchHarborIslandWidget.appex"
rm -rf "$widget_appex"
if (( native_island_ready )); then
  echo "▸ 编译 macOS 27.3 原生灵动岛扩展 (NotchHarborIslandWidget.appex)"
  mkdir -p "$widget_appex/Contents/MacOS" "$widget_appex/Contents/Resources/BrandIcons" "$resources/BrandIcons"
  cp "$repo_dir/NotchHarborIslandWidget/Info.plist" "$widget_appex/Contents/Info.plist"
  # The widget is compiled separately from the Xcode target. Keep both
  # versions identical so PluginKit can rank this build with its host.
  for version_key in CFBundleShortVersionString CFBundleVersion; do
    host_version=$(/usr/bin/plutil -extract "$version_key" raw -o - "$app/Contents/Info.plist")
    /usr/bin/plutil -replace "$version_key" -string "$host_version" "$widget_appex/Contents/Info.plist"
  done

  extract_widget_icon() {
    setopt local_options nullglob
    local name="$1"
    shift
    local out="$widget_appex/Contents/Resources/BrandIcons/${name}.png"
    local app_out="$resources/BrandIcons/${name}.png"
    for pattern in "$@"; do
      for src in $~pattern; do
        if [[ -f "$src" ]]; then
          if sips -s format png -z 128 128 "$src" --out "$out" >/dev/null 2>&1 && [[ -s "$out" ]]; then
            cp -f "$out" "$app_out" 2>/dev/null || true
            return 0
          fi
        fi
      done
    done
    return 0
  }

  # 优先复用 Agent HUD 官方品牌图标，缺失时回退本地 App 图标
  agenthud_assets="/Applications/Agent HUD.app/Contents/Resources/remote-page/assets"
  extract_widget_icon "claude" \
    "$agenthud_assets/claude-*.png" \
    "$repo_dir/boringNotch/Assets.xcassets/AgentClaude.imageset/claude.png" \
    "/Applications/Claude.app/Contents/Resources/electron.icns"
  extract_widget_icon "codex" \
    "$agenthud_assets/chatgpt-*.png" \
    "/Applications/ChatGPT.app/Contents/Resources/icon-codex-dark-color.png" \
    "/Applications/ChatGPT.app/Contents/Resources/electron.icns"
  extract_widget_icon "antigravity" \
    "$agenthud_assets/antigravity-*.png" \
    "/Applications/Antigravity.app/Contents/Resources/icon.icns"
  extract_widget_icon "gemini" \
    "/Applications/Gemini.app/Contents/Resources/AppIcon.icns"
  extract_widget_icon "cursor" \
    "$agenthud_assets/cursor-*.png"
  extract_widget_icon "codebuddy" \
    "$agenthud_assets/codebuddy-*.png" \
    "/Applications/CodeBuddy.app/Contents/Resources/CodeBuddy.icns"
  extract_widget_icon "copilot" \
    "$agenthud_assets/copilot-*.png" \
    "/Applications/Visual Studio Code.app/Contents/Resources/Code.icns"
  extract_widget_icon "opencode" \
    "$agenthud_assets/opencode-*.png"
  extract_widget_icon "doubao" \
    "/Applications/Doubao.app/Contents/Resources/app.icns"
  extract_widget_icon "orca" \
    "/Applications/Orca.app/Contents/Resources/icon.icns"
  extract_widget_icon "deepseek" \
    "$agenthud_assets/deepseek-*.png"

  arch_flag="$(uname -m)"
  xcrun swiftc \
    -target "${arch_flag}-apple-macos27.3" \
    -I "$shim_dir" \
    -sdk "$sdk_path" \
    -Xfrontend -disable-availability-checking \
    -swift-version 5 \
    -module-name Notch_Harbor \
    -DENABLE_MACOS_NATIVE_ISLAND \
    -O \
    "$repo_dir/boringNotch/components/Notch/ThinkingOrbsEngine.swift" \
    "$repo_dir/boringNotch/components/Notch/NativeIslandAttributes.swift" \
    "$repo_dir/NotchHarborIslandWidget/NotchHarborIslandWidget.swift" \
    "$repo_dir/NotchHarborIslandWidget/main.swift" \
    -framework SwiftUI -framework WidgetKit -framework ActivityKit -framework AppIntents -framework AppKit \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -o "$widget_appex/Contents/MacOS/NotchHarborIslandWidget"

  codesign --force --sign "$sign_identity" --entitlements "$repo_dir/NotchHarborIslandWidget/Entitlements.plist" --timestamp=none "$widget_appex"
fi

codesign --force --sign "$sign_identity" --timestamp=none "$app/Contents/Frameworks/MediaRemoteAdapter.framework"
codesign --force --sign "$sign_identity" --timestamp=none --preserve-metadata=entitlements,flags "$helper"
codesign --force --sign "$sign_identity" --timestamp=none --preserve-metadata=entitlements,flags "$app"
codesign --verify --deep --strict "$app"

if (( native_island_ready )); then
  if [[ "${NOTCH_HARBOR_REGISTER_WIDGET:-1}" == "1" ]]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app" || true
    pluginkit -a "$widget_appex" 2>/dev/null || true
  fi
  if [[ "$sign_identity" == "-" ]]; then
    echo "⚠️ 提示: 当前使用 ad-hoc 签名，macOS 27.3 原生灵动岛扩展需开发者证书签名 (NOTCH_HARBOR_SIGNING_IDENTITY) 才可被系统加载。"
  fi
fi

printf '\nBuild verified\n%s\n' "$app"
