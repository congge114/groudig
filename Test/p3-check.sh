#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
d="$PWD/.build/P3Check"
mkdir -p "$d/MacOS" "$d/Frameworks"
cp Groudig.app/Contents/Frameworks/libvosk.dylib "$d/Frameworks/"
files=()
for file in Sources/*.swift; do
    case "$file" in Sources/App.swift|Sources/Check.swift) continue;; esac
    files+=("$file")
done
swiftc -swift-version 5 -target arm64-apple-macos14 -module-cache-path "$PWD/.build/ModuleCache" -parse-as-library -import-objc-header Sources/Vosk.h "${files[@]}" Test/P3Check.swift "$d/Frameworks/libvosk.dylib" -o "$d/MacOS/P3Check"
"$d/MacOS/P3Check"
