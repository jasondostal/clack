import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// simctl writes RGBA PNGs. Export RGB for App Store Connect. Refuse any
// conversion that changes even a single decoded pixel or the dimensions.
func decode(_ data: Data) -> CGImage {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { fatalError("Could not decode screenshot") }
    return image
}

func bitmap(_ image: CGImage, _ alpha: CGImageAlphaInfo) -> CGContext {
    let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: 4 * image.width, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: alpha.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context
}

func export(_ file: URL) throws {
    let image = decode(try Data(contentsOf: file))
    let rgb = bitmap(image, .noneSkipLast).makeImage()!
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, rgb, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("Could not encode PNG") }
    let saved = decode(data as Data)
    let before = bitmap(image, .premultipliedLast)
    let after = bitmap(saved, .premultipliedLast)
    guard saved.width == image.width, saved.height == image.height,
          saved.alphaInfo == .none || saved.alphaInfo == .noneSkipLast || saved.alphaInfo == .noneSkipFirst,
          memcmp(before.data!, after.data!, image.width * 4 * image.height) == 0
    else { fatalError("Unexpected change in \(file.lastPathComponent)") }
    try (data as Data).write(to: file, options: .atomic)
}

for argument in CommandLine.arguments.dropFirst() {
    try autoreleasepool { try export(URL(fileURLWithPath: argument)) }
}
