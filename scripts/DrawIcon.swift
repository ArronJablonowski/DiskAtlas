import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct DrawIcon {
    static func main() {
        let side = 1024
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                               bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let tile = CGRect(x: 92, y: 92, width: 840, height: 840)
        DiskUsageArtwork.draw(in: canvas, bounds: tile)

        let url = URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL
        let destination = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, canvas.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { exit(EXIT_FAILURE) }
    }
}
