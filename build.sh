#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$ROOT_DIR/build/Nocturne.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
ICON_PATH="$ROOT_DIR/Resources/Nocturne.icns"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

# Generate the icon only if the bundled asset is missing.
if [ ! -f "$ICON_PATH" ]; then
    ICONSET_DIR="$(mktemp -d)/Nocturne.iconset"
    mkdir -p "$ICONSET_DIR"
    swift - "$ICONSET_DIR" <<'SWIFT'
import AppKit

let outDir = CommandLine.arguments[1]
let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: px, height: px)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let inset = CGFloat(px) * 0.08
    let bgRect = rect.insetBy(dx: inset, dy: inset)
    let radius = bgRect.width * 0.22
    let path = NSBezierPath(roundedRect: bgRect, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.14, green: 0.14, blue: 0.16, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.07, green: 0.07, blue: 0.09, alpha: 1.0)
    )!
    gradient.draw(in: path, angle: -90)

    NSColor(calibratedWhite: 1.0, alpha: 0.10).setStroke()
    path.lineWidth = max(1, CGFloat(px) * 0.012)
    path.stroke()

    if let symbol = NSImage(systemSymbolName: "eye.fill", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: CGFloat(px) * 0.40, weight: .semibold)
            .applying(.init(paletteColors: [NSColor(calibratedRed: 0.96, green: 0.68, blue: 0.26, alpha: 1.0)]))
        let configured = symbol.withSymbolConfiguration(cfg) ?? symbol
        let symSize = configured.size
        let drawRect = NSRect(
            x: (CGFloat(px) - symSize.width) / 2,
            y: (CGFloat(px) - symSize.height) / 2,
            width: symSize.width,
            height: symSize.height
        )
        configured.draw(in: drawRect)
    }

    NSGraphicsContext.restoreGraphicsState()

    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
}
SWIFT
    iconutil -c icns "$ICONSET_DIR" -o "$ICON_PATH"
    rm -rf "$(dirname "$ICONSET_DIR")"
fi

SDK="$(xcrun --show-sdk-path)"
xcrun swiftc \
    -sdk "$SDK" \
    -parse-as-library \
    -target arm64-apple-macosx14.0 \
    -O \
    -framework AppKit \
    -framework SwiftUI \
    -framework Combine \
    -framework IOKit \
    -framework ServiceManagement \
    "$ROOT_DIR/App/NocturneApp.swift" \
    "$ROOT_DIR/Core/SleepCommand.swift" \
    "$ROOT_DIR/Core/SleepManager.swift" \
    "$ROOT_DIR/UI/PopoverView.swift" \
    -o "$MACOS_DIR/Nocturne"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ICON_PATH" "$RESOURCES_DIR/Nocturne.icns"

codesign --force --deep --sign - "$APP_DIR"
echo "Built: $APP_DIR"
