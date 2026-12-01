#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

if [[ "$(uname -s)" != "Darwin" ]]; then
    printf '%s\n' "Build the app bundle on macOS with Xcode 16 or newer." >&2
    exit 1
fi

if [[ -z "${DEVELOPER_DIR:-}" && -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]]; then
    selected_developer_dir="$(xcode-select -p 2>/dev/null || true)"
    if [[ ! -x "$selected_developer_dir/usr/bin/xcodebuild" ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
fi

swift_build=(xcrun swift build --configuration release "$@")
"${swift_build[@]}" --product VisionCullApp
"${swift_build[@]}" --product visioncull \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$PWD/Scripts/CLI-Info.plist"
bin_dir="$("${swift_build[@]}" --show-bin-path)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/visioncull-package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/VisionCull.app"
mkdir -p "$app/Contents/MacOS" dist
install -m 755 "$bin_dir/VisionCullApp" "$app/Contents/MacOS/VisionCull"
install -m 644 Scripts/App-Info.plist "$app/Contents/Info.plist"
install -m 755 "$bin_dir/visioncull" "$stage/visioncull"
plutil -lint "$app/Contents/Info.plist" Scripts/CLI-Info.plist
codesign --force --sign - "$app"
codesign --force --sign - "$stage/visioncull"
codesign --verify --strict "$app"
codesign --verify --strict "$stage/visioncull"
"$stage/visioncull" --help >/dev/null
ditto -c -k --keepParent "$app" "$stage/VisionCull-macOS.zip"
mv "$stage/VisionCull-macOS.zip" dist/VisionCull-macOS.zip
install -m 755 "$stage/visioncull" dist/visioncull
ditto "$app" dist/VisionCull.app
