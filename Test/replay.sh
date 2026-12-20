#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
d="$PWD/.build/Replay.app/Contents"
mkdir -p "$d/MacOS" "$d/Frameworks" "$d/Resources"
cp Groudig.app/Contents/Frameworks/libvosk.dylib "$d/Frameworks/"
cp Vendor/whisper-cli "$d/MacOS/"
cp Vendor/whisper-base.bin "$d/Resources/"
cp Resources/desktop-guide.md Resources/research.md "$d/Resources/"
if [ ! -f "$d/Resources/model/am/final.mdl" ]; then cp -R Vendor/model "$d/Resources/"; fi
sed 's/Groudig/Replay/g;s/local.groudig.voice/local.groudig.replay/' Resources/Info.plist > "$d/Info.plist"
cat Sources/Session.swift Test/Replay.swift > .build/ReplaySession.swift
swiftc -swift-version 5 -target arm64-apple-macos14 -module-cache-path "$PWD/.build/ModuleCache" -parse-as-library -O -import-objc-header Sources/Vosk.h Sources/Speech.swift Sources/WebSearch.swift Sources/VoiceUpgrade.swift Sources/VisualGrounding.swift Sources/PrivacyAndMemory.swift Sources/InterfaceMemory.swift Sources/TeachCoach.swift Sources/VoiceOrb.swift Sources/ActionPointer.swift Sources/DesktopEngine.swift Sources/ScreenOverlay.swift Sources/HexFlight.swift Sources/WebReader.swift Sources/Helium.swift .build/ReplaySession.swift "$d/Frameworks/libvosk.dylib" -o "$d/MacOS/Replay"
codesign --force --sign - "$d/.."
