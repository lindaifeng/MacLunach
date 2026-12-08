#!/bin/zsh
set -euo pipefail

root_dir="${0:A:h:h}"
version="${TOUCH_ADHOC_VERSION:-1.0.0-beta.5}"
marketing_version="${version%%-*}"
build_number="${TOUCH_ADHOC_BUILD_NUMBER:-5}"
if ! [[ "$marketing_version" =~ '^[0-9]+(\.[0-9]+){0,2}$' && "$build_number" =~ '^[1-9][0-9]*$' ]]; then
  print -u2 "版本必须为数字版本（可带内测后缀），构建号必须为正整数"
  exit 2
fi
derived_data="${TOUCH_ADHOC_DERIVED_DATA_PATH:-}"
output_dmg="${TOUCH_ADHOC_OUTPUT_PATH:-$root_dir/Artifacts/一念-${version}-AdHoc-内测版.dmg}"

if [[ -z "$derived_data" ]]; then
  mkdir -p "$root_dir/.build"
  derived_data="$(mktemp -d "$root_dir/.build/adhoc-release.XXXXXX")"
fi

source_app="$derived_data/Build/Products/Release/一念.app"
staging_root="$(mktemp -d "$root_dir/.build/adhoc-staging.XXXXXX")"
signed_app="$staging_root/一念.app"
dmg_root="$(mktemp -d "$root_dir/.build/adhoc-dmg.XXXXXX")"
finder_extension="$signed_app/Contents/PlugIns/FinderExtension.appex"
screenshot_service="$signed_app/Contents/XPCServices/ScreenshotService.xpc"
file_action_service="$signed_app/Contents/XPCServices/FileActionService.xpc"
finder_entitlements="$root_dir/Extensions/FinderExtension/FinderExtension.Debug.entitlements"

print "==> 构建双架构 Release（不生成开发描述文件）"
xcodebuild \
  -project "$root_dir/Touch.xcodeproj" \
  -scheme Touch \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$derived_data" \
  MARKETING_VERSION="$marketing_version" \
  CURRENT_PROJECT_VERSION="$build_number" \
  ARCHS='arm64 x86_64' \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY='' \
  CODE_SIGN_ENTITLEMENTS='' \
  DEVELOPMENT_TEAM='' \
  PROVISIONING_PROFILE_SPECIFIER='' \
  build

if [[ ! -d "$source_app" ]]; then
  print -u2 "构建完成但未找到 App：$source_app"
  exit 1
fi

print "==> 复制 Release 产物并清除描述文件"
/usr/bin/ditto "$source_app" "$signed_app"
/usr/bin/find "$signed_app" -name embedded.provisionprofile -type f -delete
/usr/bin/xattr -cr "$signed_app"

print "==> 按由内到外顺序执行 ad hoc 签名"
while IFS= read -r framework; do
  /usr/bin/codesign --force --sign - --timestamp=none "$framework"
done < <(
  /usr/bin/find "$signed_app/Contents" -type d -name '*.framework' -print \
    | /usr/bin/awk '{ print length, $0 }' \
    | /usr/bin/sort -rn \
    | /usr/bin/cut -d' ' -f2-
)

/usr/bin/codesign --force --sign - --timestamp=none "$screenshot_service"
/usr/bin/codesign --force --sign - --timestamp=none "$file_action_service"
/usr/bin/codesign \
  --force \
  --sign - \
  --timestamp=none \
  --entitlements "$finder_entitlements" \
  "$finder_extension"
/usr/bin/codesign --force --sign - --timestamp=none "$signed_app"

print "==> 校验签名、权限、描述文件与架构"
/usr/bin/codesign --verify --deep --strict --verbose=4 "$signed_app"

signature_details="$(/usr/bin/codesign -dv --verbose=4 "$signed_app" 2>&1)"
if [[ "$signature_details" != *"Signature=adhoc"* ]]; then
  print -u2 "主应用不是 ad hoc 签名"
  exit 1
fi
if [[ "$signature_details" == *"Authority="* ]]; then
  print -u2 "主应用意外包含证书签名身份"
  exit 1
fi
if /usr/bin/find "$signed_app" -name embedded.provisionprofile -type f -print -quit | /usr/bin/grep -q .; then
  print -u2 "应用中仍存在 embedded.provisionprofile"
  exit 1
fi

for bundle in "$signed_app" "$finder_extension" "$screenshot_service" "$file_action_service"; do
  bundle_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")"
  bundle_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$bundle/Contents/Info.plist")"
  if [[ "$bundle_version" != "$marketing_version" || "$bundle_build" != "$build_number" ]]; then
    print -u2 "组件版本与交付版本不一致：$bundle（$bundle_version / $bundle_build）"
    exit 1
  fi
  entitlements="$(/usr/bin/codesign -d --entitlements :- "$bundle" 2>/dev/null || true)"
  if [[ "$entitlements" == *"com.apple.security.application-groups"* ]]; then
    print -u2 "发现不能用于免费分发的 App Group 权限：$bundle"
    exit 1
  fi
done

extension_entitlements="$(/usr/bin/codesign -d --entitlements :- "$finder_extension" 2>/dev/null)"
if [[ "$extension_entitlements" != *"com.apple.security.app-sandbox"* ]]; then
  print -u2 "Finder Extension 缺少 App Sandbox 权限"
  exit 1
fi

typeset -a binaries
binaries=(
  "$signed_app/Contents/MacOS/一念"
  "$finder_extension/Contents/MacOS/FinderExtension"
  "$screenshot_service/Contents/MacOS/ScreenshotService"
  "$file_action_service/Contents/MacOS/FileActionService"
)
for binary in "${binaries[@]}"; do
  architectures="$(/usr/bin/lipo -archs "$binary")"
  if [[ "$architectures" != *"arm64"* || "$architectures" != *"x86_64"* ]]; then
    print -u2 "二进制不是 Universal：$binary（$architectures）"
    exit 1
  fi
done

print "==> 生成 DMG"
/usr/bin/ditto "$signed_app" "$dmg_root/一念.app"
/bin/ln -s /Applications "$dmg_root/应用程序"
/bin/mkdir -p "${output_dmg:h}"
/usr/bin/hdiutil create \
  -volname "一念" \
  -srcfolder "$dmg_root" \
  -ov \
  -format UDZO \
  "$output_dmg"

print "==> 最终产物"
/usr/bin/stat -f '大小：%z bytes' "$output_dmg"
LC_ALL=C /usr/bin/openssl dgst -sha256 "$output_dmg"
print "DMG：$output_dmg"
print "签名应用：$signed_app"
print "DerivedData：$derived_data"
