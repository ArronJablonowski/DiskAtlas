import CoreGraphics

enum DiskUsageArtwork {
    /// Draws the shared sidebar and macOS icon artwork in a square, y-up coordinate space.
    static func draw(in context: CGContext, bounds: CGRect) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: bounds.minX, y: bounds.minY)
        context.scaleBy(x: bounds.width / 48, y: bounds.height / 48)

        let tile = CGRect(x: 0, y: 0, width: 48, height: 48)
        let shape = CGPath(roundedRect: tile, cornerWidth: 13, cornerHeight: 13, transform: nil)
        let colors = [
            CGColor(red: 0.04, green: 0.14, blue: 0.13, alpha: 1),
            CGColor(red: 0.08, green: 0.39, blue: 0.32, alpha: 1)
        ]
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: colors as CFArray, locations: [0, 1])!

        context.addPath(shape)
        context.clip()
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 48, y: 48),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

        let inset = tile.insetBy(dx: 0.5, dy: 0.5)
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.13))
        context.setLineWidth(1)
        context.addPath(CGPath(roundedRect: inset, cornerWidth: 12.5, cornerHeight: 12.5, transform: nil))
        context.strokePath()

        context.translateBy(x: 5, y: 5)
        context.scaleBy(x: 38.0 / 620, y: 38.0 / 620)
        drawRings(in: context)
    }

    private static func drawRings(in context: CGContext) {
        let center = CGPoint(x: 310, y: 310)
        context.setStrokeColor(CGColor(red: 0.45, green: 0.84, blue: 0.69, alpha: 0.24))
        context.setLineWidth(29)
        for radius: CGFloat in [114, 189, 264] {
            context.strokeEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                             width: radius * 2, height: radius * 2))
        }

        context.setLineCap(.round)
        func arc(_ radius: CGFloat, from start: CGFloat, to end: CGFloat, tint: CGColor) {
            context.setStrokeColor(tint)
            context.addArc(center: center, radius: radius, startAngle: .pi * start / 180,
                           endAngle: .pi * end / 180, clockwise: false)
            context.strokePath()
        }

        arc(114, from: 95, to: 303, tint: CGColor(red: 0.65, green: 0.98, blue: 0.83, alpha: 1))
        arc(189, from: 38, to: 237, tint: CGColor(red: 0.45, green: 0.93, blue: 0.75, alpha: 1))
        arc(189, from: 255, to: 348, tint: CGColor(red: 0.29, green: 0.73, blue: 0.62, alpha: 1))
        arc(264, from: 90, to: 192, tint: CGColor(red: 0.54, green: 0.93, blue: 0.81, alpha: 1))
        arc(264, from: 210, to: 333, tint: CGColor(red: 0.34, green: 0.77, blue: 0.71, alpha: 1))
    }
}
