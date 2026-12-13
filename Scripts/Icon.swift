import AppKit

// Draw at each native icon size. No external assets or design tools required.
func ink(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

func draw(mobile: Bool = false) {
    let tile = mobile ? NSBezierPath(rect: CGRect(x: 0, y: 0, width: 1024, height: 1024))
        : NSBezierPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), xRadius: 190, yRadius: 190)
    NSGradient(starting: ink(0x103C49), ending: ink(0x1A9B89))!.draw(in: tile, angle: 60)
    NSGraphicsContext.saveGraphicsState()
    var transform = AffineTransform()
    transform.translate(x: 495, y: 520)
    transform.rotate(byDegrees: -8)
    (transform as NSAffineTransform).concat()
    let sheet = NSBezierPath(roundedRect: CGRect(x: -224, y: -281, width: 448, height: 562),
                             xRadius: 38, yRadius: 38)
    let shadow = NSShadow()
    shadow.shadowBlurRadius = 26
    shadow.shadowOffset = NSSize(width: 0, height: -18)
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.26)
    shadow.set()
    ink(0xFFFCF0).setFill()
    sheet.fill()
    NSGraphicsContext.restoreGraphicsState()
    func stroke(_ coords: [(CGFloat, CGFloat)], _ width: CGFloat, _ hex: Int) {
        let path = NSBezierPath()
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        ink(hex).setStroke()
        for (i, p) in coords.enumerated() {
            let point = NSPoint(x: p.0, y: p.1)
            if i == 0 { path.move(to: point) } else { path.line(to: point) }
        }
        path.stroke()
    }
    stroke([(386,687),(543,665)], 34, 0x18796E)
    stroke([(371,592),(642,554)], 20, 0xA9C8BF)
    stroke([(360,520),(555,493)], 20, 0xA9C8BF)
    stroke([(334,345),(421,437),(401,342),(467,390),(478,354),(554,373)], 21, 0x176A62)
    stroke([(583,367),(804,647)], 86, 0x133F44)
    stroke([(580,365),(805,647)], 62, 0xFFAF51)
    stroke([(556,331),(583,367)], 30, 0x133F44)
    stroke([(740,613),(786,577)], 18, 0x133F44)
}

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--ios" {
    let context = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    context.translateBy(x: -77, y: -77)
    context.scaleBy(x: 1.15, y: 1.15)
    draw(mobile: true)
    let output = URL(fileURLWithPath: CommandLine.arguments[2])
    let writer = CGImageDestinationCreateWithURL(output as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(writer, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(writer) else { fatalError("Cannot save iOS icon") }
    exit(0)
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let n = points * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.cgContext.scaleBy(x: CGFloat(n) / 1024, y: CGFloat(n) / 1024)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
