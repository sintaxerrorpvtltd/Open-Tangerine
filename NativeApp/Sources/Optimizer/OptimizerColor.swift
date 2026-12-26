import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum OptimizerColor {
    /// pngquant and Guetzli ignore embedded colour profiles. Converting the pixels to sRGB first
    /// keeps the colours right, for example in Mac screenshots, which use the display's profile.
    /// Rotation is left alone; the engine restores the orientation note afterwards.
    @Sendable static func convertToSRGB(_ input: URL, _ output: URL) throws {
        guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw OpenTangerineError.unreadable(input) }
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let alpha: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue) else {
            throw OpenTangerineError.encodeFailed("an sRGB copy")
        }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let converted = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw OpenTangerineError.encodeFailed("an sRGB copy")
        }
        CGImageDestinationAddImage(destination, converted, nil)
        guard CGImageDestinationFinalize(destination) else { throw OpenTangerineError.encodeFailed("an sRGB copy") }
    }
}
