import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let edge = size * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: edge, pixelsHigh: edge,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        let graphics = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = graphics
        let ctx = graphics.cgContext
        ctx.scaleBy(x: CGFloat(edge) / 1024, y: CGFloat(edge) / 1024)
        let base = NSBezierPath(roundedRect: NSRect(x: 95, y: 95, width: 834, height: 834),
                                xRadius: 202, yRadius: 202)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 30,
                      color: NSColor.black.withAlphaComponent(0.26).cgColor)
        NSColor.systemBlue.setFill()
        base.fill()
        ctx.restoreGState()
        NSGradient(colors: [
            NSColor(srgbRed: 0.25, green: 0.84, blue: 0.84, alpha: 1),
            NSColor(srgbRed: 0.06, green: 0.46, blue: 0.85, alpha: 1),
            NSColor(srgbRed: 0.18, green: 0.23, blue: 0.68, alpha: 1)
        ])!.draw(in: base, angle: -63)
        ctx.translateBy(x: 512, y: 512)
        ctx.concatenate(CGAffineTransform(a: 1, b: 0, c: 0.19, d: 1, tx: 0, ty: 0))
        for (row, width) in [470, 315, 470].enumerated() {
            let rect = NSRect(x: -235, y: 134 - 200 * row, width: width, height: 132)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 66, yRadius: 66).fill()
        }
        NSColor(srgbRed: 0.47, green: 1, blue: 0.89, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 125, y: -66, width: 132, height: 132)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try rep.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
    }
}
