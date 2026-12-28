// Draws the app icon set and the menu bar icon from one square picture: swift icon.swift icon.jpg out-dir
import AppKit

let art = NSImage(contentsOfFile: CommandLine.arguments[1])!
let out = CommandLine.arguments[2]

/// Writes a px-wide PNG with `crop` of the 1024 px picture in a rounded square that leaves `margin` (a share of px) free.
func write(_ name: String, px: Int, margin: CGFloat, crop: NSRect) throws {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.imageInterpolation = .high
    let box = NSRect(x: 0, y: 0, width: px, height: px).insetBy(dx: CGFloat(px) * margin, dy: CGFloat(px) * margin)
    NSBezierPath(roundedRect: box, xRadius: box.width * 0.225, yRadius: box.width * 0.225).addClip()
    let k = art.size.width / 1024
    art.draw(in: box, from: NSRect(x: crop.minX * k, y: crop.minY * k, width: crop.width * k, height: crop.height * k),
             operation: .copy, fraction: 1)
    NSGraphicsContext.current!.flushGraphics()
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
}

let whole = NSRect(x: 0, y: 0, width: 1024, height: 1024)
try FileManager.default.createDirectory(atPath: "\(out)/icon.iconset", withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    try write("icon.iconset/icon_\(pt)x\(pt)", px: pt, margin: 100 / 1024, crop: whole)
    try write("icon.iconset/icon_\(pt)x\(pt)@2x", px: pt * 2, margin: 100 / 1024, crop: whole)
}
// The menu bar shows 18 points, too small for the lettering: only the ear and the face (origin at the bottom left).
let face = NSRect(x: 110, y: 200, width: 824, height: 824)
try write("menu", px: 18, margin: 0, crop: face)
try write("menu@2x", px: 36, margin: 0, crop: face)
