#!/bin/zsh
set -euo pipefail

project_dir="$(cd "$(dirname "$0")" && pwd)"
app_name="吉他谱视频提取器.app"
app_install_dir="$HOME/Applications"
app_contents="$app_install_dir/$app_name/Contents"

cd "$project_dir"
swift build -c release
mkdir -p "$app_contents/MacOS" "$app_contents/Resources"
cp "$project_dir/.build/release/吉他谱视频提取器" "$app_contents/MacOS/吉他谱视频提取器"
cp "$project_dir/Resources/AppIcon.icns" "$app_contents/Resources/AppIcon.icns"
cat > "$app_contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>吉他谱视频提取器</string>
    <key>CFBundleIdentifier</key><string>local.mac.guitartabextractor</string>
    <key>CFBundleName</key><string>吉他谱视频提取器</string>
    <key>CFBundleDisplayName</key><string>吉他谱视频提取器</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleShortVersionString</key><string>1.1.1</string>
    <key>CFBundleVersion</key><string>15</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSScreenCaptureUsageDescription</key><string>用于在你选择并授权后采集指定视频窗口中的谱面画面；所有处理均在本机进行。</string>
</dict>
</plist>
PLIST
chmod +x "$app_contents/MacOS/吉他谱视频提取器"
# Keep the designated requirement stable across local rebuilds so TCC can
# identify this app by its bundle identifier instead of the changing CDHash.
codesign --force --deep --sign - --identifier local.mac.guitartabextractor \
    --requirements '=designated => identifier "local.mac.guitartabextractor"' \
    "$app_install_dir/$app_name"
printf 'Installed: %s\n' "$app_install_dir/$app_name"
printf 'Launch manually from Finder or Spotlight when ready.\n'
