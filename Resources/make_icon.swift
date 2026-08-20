import AppKit
import CoreGraphics

let canvas = 1024.0
let image = NSImage(size: NSSize(width: canvas, height: canvas))
image.lockFocus()

// Rounded-rect background with the app's violet -> blue gradient.
let path = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: canvas, height: canvas), xRadius: 220, yRadius: 220)
let gradient = NSGradient(colors: [
    NSColor(calibratedRed: 0.55, green: 0.32, blue: 0.95, alpha: 1),
    NSColor(calibratedRed: 0.22, green: 0.45, blue: 0.98, alpha: 1),
])!
gradient.draw(in: path, angle: -70)

// White bolt (SF Symbol), tinted white over the gradient.
let symbolSize = 560.0
if let symbol = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 560, weight: .bold)) {
    let symbolRect = NSRect(x: (canvas - symbolSize) / 2, y: (canvas - symbolSize) / 2, width: symbolSize, height: symbolSize)
    symbol.draw(in: symbolRect)
    NSColor.white.set()
    symbolRect.fill(using: .sourceAtop)
}

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("failed to render icon")
}
try png.write(to: URL(fileURLWithPath: "/tmp/freebuff-icon.png"))
print("icon written: /tmp/freebuff-icon.png")
