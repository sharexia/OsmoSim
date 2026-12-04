#!/bin/bash
# 编 Release 并打成 OsmoSim.app(带 Info.plist, ad-hoc 签名), 双击即可运行。
# 用法: scripts/make-app.sh [输出目录, 默认 ./dist]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-dist}"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/OsmoSim"
APP="$OUT/OsmoSim.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/OsmoSim"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.tvunetworks.osmosim</string>
    <key>CFBundleName</key><string>OsmoSim</string>
    <key>CFBundleExecutable</key><string>OsmoSim</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key><string>OsmoSim 在局域网上扮演 DJI 相机, 需要与手机互发数据。</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP"
echo "已生成 $APP"
