#!/bin/bash
# Builds "Pomodoro Lock.app" (Intel + Apple Silicon) and an installer PKG ready to send.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Pomodoro Lock"
BUNDLE_ID="local.pomodoro-lock"
OUT="dist"                     # only the installer goes here
APP="build/$APP_NAME.app"      # intermediate app bundle
TMP="$(mktemp -d)"

rm -rf "build" "$OUT/Pomodoro-Lock.pkg"
mkdir -p "$OUT" "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "• Compiling (arm64 + x86_64)…"
swiftc -O -target arm64-apple-macos12  lock.swift -o "$TMP/lock-arm64"
swiftc -O -target x86_64-apple-macos12 lock.swift -o "$TMP/lock-x86_64"
lipo -create "$TMP/lock-arm64" "$TMP/lock-x86_64" -output "$APP/Contents/MacOS/PomodoroLock"

echo "• Drawing app icon…"
cat > "$TMP/icon.swift" <<'SWIFT'
import Cocoa
let iconset = CommandLine.arguments[1]
for (name, px) in [("16x16",16),("16x16@2x",32),("32x32",32),("32x32@2x",64),("128x128",128),
                   ("128x128@2x",256),("256x256",256),("256x256@2x",512),("512x512",512),("512x512@2x",1024)] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let k = CGFloat(px) / 1024
    NSGraphicsContext.current!.cgContext.scaleBy(x: k, y: k)
    // Background tile
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    NSColor(red: 0.85, green: 0.22, blue: 0.20, alpha: 1).setFill()
    NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185).fill()
    // White boxed P
    let line: CGFloat = 56
    let box = NSBezierPath(roundedRect: tile.insetBy(dx: 170, dy: 170), xRadius: 80, yRadius: 80)
    box.lineWidth = line
    NSColor.white.setStroke(); box.stroke()
    let font = NSFont.systemFont(ofSize: 360, weight: .black)
    let str = NSAttributedString(string: "P", attributes: [.font: font, .foregroundColor: NSColor.white])
    let g = str.boundingRect(with: tile.size, options: [.usesDeviceMetrics])
    str.draw(with: NSRect(x: 512 - g.width / 2 - g.minX, y: 512 - g.height / 2 - g.minY, width: 1024, height: 1024), options: [])
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: "\(iconset)/icon_\(name).png"))
}
SWIFT
swiftc "$TMP/icon.swift" -o "$TMP/icon"
mkdir -p "$TMP/AppIcon.iconset"
"$TMP/icon" "$TMP/AppIcon.iconset"
iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>PomodoroLock</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Sign like Dictant: Apple Development certificate + hardened runtime.
# Falls back to ad-hoc if no certificate is found.
# Use the certificate's SHA-1 hash (names can be ambiguous); skip revoked ones.
IDENTITY="${IDENTITY:-$(security find-identity -v -p codesigning | grep 'Apple Development' | grep -v REVOKED | awk '{print $2; exit}')}"
if [[ -n "$IDENTITY" ]]; then
  echo "• Signing with: $IDENTITY"
  codesign --force --deep --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
else
  echo "• Signing (ad-hoc, no certificate found)…"
  codesign --force --deep --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"

echo "• Building installer PKG…"
# The installer puts the app into /Applications without the quarantine flag,
# so only the .pkg itself needs "Open Anyway" in Privacy & Security.
# Non-relocatable: always install into /Applications. By default the
# installer "updates" any copy with the same bundle id found elsewhere on
# disk (e.g. this dist/ folder) instead of putting the app into /Applications.
ROOT_DIR="$TMP/pkgroot"
mkdir -p "$ROOT_DIR"
cp -R "$APP" "$ROOT_DIR/"
pkgbuild --analyze --root "$ROOT_DIR" "$TMP/component.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$TMP/component.plist"
pkgbuild --quiet \
  --root "$ROOT_DIR" \
  --component-plist "$TMP/component.plist" \
  --identifier "$BUNDLE_ID" \
  --version "1.0" \
  --install-location "/Applications" \
  "$OUT/Pomodoro-Lock.pkg"

rm -rf "$TMP"
echo "Done: $OUT/Pomodoro-Lock.pkg"
