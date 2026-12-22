#!/bin/bash
set -eu
cd "$(dirname "$0")"
# Keep the same designated requirement across local updates when a local identity is used.
# Pass GROUDIG_SIGN_IDENTITY=- for ad-hoc signing on fresh machines.
identity="${GROUDIG_SIGN_IDENTITY:-1235C5AC46D1C6FDBBF92AD69FA944C39E24C732}"
if [ "$identity" != "-" ] && ! security find-identity -p codesigning | grep -Fq "$identity"; then
    echo "缺少 Groudig 本机签名身份（可用 GROUDIG_SIGN_IDENTITY=- 进行 ad-hoc 构建）。已停止构建，现有应用未更改。" >&2
    exit 1
fi
sign_groudig() {
    codesign --force --timestamp=none --sign "$identity" "$1"
}
stage="$PWD/.build/signed/Groudig"
if [ -d "$stage.stage" ]; then mv "$stage.stage" "$stage.app"; fi
app="$stage.app/Contents"
# Keep only the installed copy discoverable as an application between builds.
trap 'if [ -d "$stage.app" ]; then mv "$stage.app" "$stage.stage"; fi' EXIT
mkdir -p "$app/MacOS" "$app/Resources" "$app/Frameworks" .build/ModuleCache
cp Resources/Info.plist "$app/"
cp Vendor/whisper-cli "$app/MacOS/"
sign_groudig "$app/MacOS/whisper-cli"
cp Vendor/whisper-base.bin Vendor/whisper-*-LICENSE "$app/Resources/"
cp Resources/desktop-guide.md Resources/ax-preview.md Resources/screen-watch.md Resources/research.md Resources/Groudig.icns "$app/Resources/"
if [ ! -f "$app/Resources/model/am/final.mdl" ]; then cp -R Vendor/model "$app/Resources/"; fi
cp Vendor/libvosk.dylib "$app/Frameworks/"
install_name_tool -id @executable_path/../Frameworks/libvosk.dylib "$app/Frameworks/libvosk.dylib"
sign_groudig "$app/Frameworks/libvosk.dylib"
swiftc -swift-version 5 -target arm64-apple-macos14 -module-cache-path "$PWD/.build/ModuleCache" -parse-as-library -O -import-objc-header Sources/Vosk.h Sources/*.swift "$app/Frameworks/libvosk.dylib" -o "$app/MacOS/Groudig"
sign_groudig "$app/.."
if [ "$identity" != "-" ]; then
    requirement="identifier \"local.groudig.voice\" and certificate leaf = H\"$identity\""
    codesign --verify --deep --strict -R="$requirement" "$app/.."
    ditto "$app" "$PWD/Groudig.app/Contents"
    codesign --verify --deep --strict -R="$requirement" "$PWD/Groudig.app"
else
    codesign --verify --deep --strict "$app/.."
    ditto "$app" "$PWD/Groudig.app/Contents"
    codesign --verify --deep --strict "$PWD/Groudig.app"
fi
