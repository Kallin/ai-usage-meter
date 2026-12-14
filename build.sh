#!/bin/sh
set -eu

cd "$(dirname "$0")"
project_dir=$(pwd -P)
build_dir="$project_dir/build"
contents="$build_dir/AI Usage Meter.app/Contents"
module_cache="$build_dir/module-cache"
mkdir -p "$module_cache" "$build_dir/tmp" "$contents/MacOS" "$contents/Resources"

TMPDIR="$build_dir/tmp" CLANG_MODULE_CACHE_PATH="$module_cache" SWIFT_MODULE_CACHE_PATH="$module_cache" \
    swiftc -O -j 1 -target "$(uname -m)-apple-macos13.0" -module-cache-path "$module_cache" \
    -framework AppKit -framework SwiftUI -framework Charts -framework Carbon -framework UserNotifications \
    -o "$contents/MacOS/AIUsageMeter" \
    macos/MenuBar.swift macos/UsageModel.swift macos/Capsule.swift macos/DashboardView.swift macos/Preview.swift
cp "$project_dir/usage.py" "$contents/Resources/usage.py"

cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>AIUsageMeter</string>
    <key>CFBundleIdentifier</key>
    <string>local.ai-usage-meter</string>
    <key>CFBundleName</key>
    <string>AI Usage Meter</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleVersion</key>
    <string>4.0</string>
    <key>CFBundleShortVersionString</key>
    <string>4.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST

if command -v codesign >/dev/null 2>&1; then
    codesign --force --sign - "$build_dir/AI Usage Meter.app" >/dev/null 2>&1 || true
fi

printf 'Built %s\n' "$build_dir/AI Usage Meter.app"
