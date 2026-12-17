#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output_dir="${WINDOW_SWITCHER_OUTPUT_DIR:-$root/dist}"
app="$output_dir/Window Switcher.app"
generator="$root/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"
[ -d "$app" ] && [ -x "$generator" ] || { echo "请先构建应用。" >&2; exit 1; }
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
case "$version" in *[!0-9.]*|'') echo "无效的版本号。" >&2; exit 1;; esac
dmg="$output_dir/WindowSwitcher-$version-macos-arm64.dmg"
[ -f "$dmg" ] || { echo "请先构建对应版本的 DMG。" >&2; exit 1; }
key_generator="$root/.build/artifacts/sparkle/Sparkle/bin/generate_keys"
expected_key=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$app/Contents/Info.plist")
actual_key=$("$key_generator" --account local.windowswitcher.updates -p)
[ "$expected_key" = "$actual_key" ] || { echo "钥匙串的更新签名公钥与应用不匹配。" >&2; exit 1; }
output="$output_dir/update-$version"
[ ! -e "$output" ] || { echo "更新目录已存在：$output" >&2; exit 1; }
mkdir -p "$output"
cp "$dmg" "$output/"
"$generator" --account local.windowswitcher.updates --download-url-prefix "https://github.com/luckalphie/WindowSwitcher/releases/download/v$version/" "$output"
echo "请将 $output 中的 DMG 和 appcast.xml 上传至 v$version Release。"
