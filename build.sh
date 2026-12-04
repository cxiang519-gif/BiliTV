#!/bin/bash
# BiliTV build script.
#
# Produces ./BiliTV.app in this directory. The app is
# ad-hoc signed by default; set SIGN_IDENTITY to a
# codesigning identity name if you have one (a stable
# identity keeps macOS permissions across rebuilds).
#
# Requirements: macOS 14+, Xcode command line tools
# (swift), a Rust toolchain (cargo), git.
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$(pwd)"
DANMU_COMMIT=d28b8aed03e6da6df47469ac22771dc40ae228f4

# 1. BiliKit comes from DanmuTV, pinned to the commit
#    this project is developed against, plus the two
#    local patches in ./patches.
if [ ! -d "$ROOT/DanmuTV/Packages/BiliKit" ]; then
    git clone https://github.com/CurryFishBalls9527/DanmuTV.git "$ROOT/DanmuTV"
fi
git -C "$ROOT/DanmuTV" checkout -q "$DANMU_COMMIT"
for p in "$ROOT"/patches/*.patch; do
    if git -C "$ROOT/DanmuTV" apply --check "$p" 2>/dev/null; then
        git -C "$ROOT/DanmuTV" apply "$p"
        echo "applied $p"
    fi
done

# 2. The remote-control bridge (a fork of atv-core).
(cd "$ROOT/bridge" && cargo build --release -p atv-cli)

# 3. The app itself.
(cd "$ROOT/app" && swift build -c release)

# 4. Assemble the bundle.
APP="$ROOT/BiliTV.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$ROOT/app/.build/release/BiliTV" "$APP/Contents/MacOS/BiliTV"
cp "$ROOT/bridge/target/release/atv-cli" "$APP/Contents/Helpers/atv-cli"
if [ -f "$ROOT/AppIcon.icns" ]; then
    cp "$ROOT/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
elif [ -f "$ROOT/tools/makeicon.swift" ]; then
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    swift "$ROOT/tools/makeicon.swift" "$ICONSET" \
        && iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" || true
fi
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
<key>CFBundleIdentifier</key><string>local.bilitv</string>
<key>CFBundleName</key><string>BiliTV</string>
<key>CFBundleDisplayName</key><string>BiliTV</string>
<key>CFBundleExecutable</key><string>BiliTV</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0.11</string>
<key>CFBundleVersion</key><string>55</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSAllowsArbitraryLoads</key><true/>
</dict>
</plist>
PLIST

# 5. Sign (helper first, then the bundle).
IDENTITY="${SIGN_IDENTITY:--}"
codesign --force --sign "$IDENTITY" --identifier local.bilitv.atv-cli "$APP/Contents/Helpers/atv-cli"
codesign --force --sign "$IDENTITY" --identifier local.bilitv "$APP"
echo "Built $APP"
echo "Run it, then on your iPhone open the Remote app, pick \"BiliTV\", PIN 1111."
