import Foundation
import ImageIO
import PolkaCore
import UniformTypeIdentifiers

/// Turns pasteboard picture data into a `ClipboardImage` with ImageIO, which
/// is safe to call off the main thread. Large pictures take hundreds of
/// milliseconds to re-encode, so this never runs on the main actor.
public enum ClipboardImageCodec {
    /// Longest side of the preview shown in the clipboard list, in pixels
    /// (it is drawn at half that size in points).
    public static let previewPixelSize = 192
    static let maximumSourceBytes = ClipboardHistory.maximumImageBytes * 4

    /// A small compressed image can expand to a very large bitmap. Allow
    /// 6K screenshots at 8 bits per channel, scaling down for deeper color.
    static func fitsBitmapBudget(width: Int, height: Int, depth: Int) -> Bool {
        guard (1...32_768).contains(width), (1...32_768).contains(height), (1...32).contains(depth) else {
            return false
        }
        let bytesPerPixel = depth <= 8 ? 4 : (depth <= 16 ? 8 : 16)
        return width * height * bytesPerPixel <= 96 * 1024 * 1024
    }

    private static func checkedSource(_ data: Data, png: Bool) -> (source: CGImageSource, width: Int, height: Int)? {
        guard !data.isEmpty, data.count <= (png ? ClipboardHistory.maximumImageBytes : maximumSourceBytes),
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            !png || CGImageSourceGetType(source) == UTType.png.identifier as CFString,
            CGImageSourceGetCount(source) > 0,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            fitsBitmapBudget(width: width, height: height, depth: properties[kCGImagePropertyDepth] as? Int ?? 8)
        else { return nil }
        return (source, width, height)
    }

    /// Raw picture bytes as copied: PNG kept as is, anything else ImageIO
    /// reads (TIFF from Preview or Photos, JPEG, HEIC) converted to PNG.
    public enum Source: Sendable {
        case png(Data)
        case other(Data)
    }

    public static func makeImage(from source: Source) -> ClipboardImage? {
        let limit = ClipboardHistory.maximumImageBytes
        let png: Data
        switch source {
        case .png(let data):
            guard data.count <= limit else { return nil }
            png = data
        case .other(let data):
            guard let converted = pngData(from: data), converted.count <= limit else { return nil }
            png = converted
        }
        guard let image = checkedSource(png, png: true), let preview = preview(of: image.source)
        else { return nil }
        return ClipboardImage(png: png, pixelWidth: image.width, pixelHeight: image.height, preview: preview)
    }

    /// TIFF for apps that can't paste PNG. Made only when such an app asks.
    public static func tiffData(fromPNG png: Data) -> Data? {
        guard let checked = checkedSource(png, png: true),
            let image = CGImageSourceCreateImageAtIndex(checked.source, 0, nil)
        else { return nil }
        return encode(image, as: .tiff)
    }

    static func pngData(from data: Data) -> Data? {
        guard let checked = checkedSource(data, png: false),
            let image = CGImageSourceCreateImageAtIndex(checked.source, 0, nil)
        else { return nil }
        return encode(image, as: .png)
    }

    private static func preview(of source: CGImageSource) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: previewPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return encode(thumbnail, as: .png)
    }

    private static func encode(_ image: CGImage, as type: UTType) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, type.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
