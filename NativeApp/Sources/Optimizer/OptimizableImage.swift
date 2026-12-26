import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

enum OptimizableFormat: String, CaseIterable, Codable, Sendable {
    case png, jpeg, gif, svg

    var title: String { rawValue.uppercased() }
    var mimeType: String { self == .svg ? "image/svg+xml" : "image/\(rawValue)" }

    static let fileExtensions: Set<String> = ["png", "jpg", "jpeg", "jpe", "gif", "svg"]
}

/// The facts about an image that must survive optimization. They are read from the file structure,
/// not from its name, and the initializer returns nil for unsupported or damaged data.
struct OptimizableImage: Equatable, Sendable {
    let format: OptimizableFormat
    private(set) var width = 0
    private(set) var height = 0
    private(set) var frameCount = 1
    /// EXIF orientation, 1...8. Anything but 1 means viewers rotate or flip the stored pixels.
    private(set) var orientation = 1
    /// The colours depend on an embedded profile or gamma that is not equivalent to sRGB.
    private(set) var hasColorProfile = false

    var isAnimated: Bool { frameCount > 1 }

    init?(data input: Data) {
        let data = input.startIndex == 0 ? input : Data(input)
        if data.starts(with: Self.pngSignature) {
            format = .png
            guard readPNG(data) else { return nil }
        } else if data.starts(with: [0xFF, 0xD8, 0xFF]) {
            format = .jpeg
            guard readJPEG(data) else { return nil }
        } else if data.starts(with: Array("GIF87a".utf8)) || data.starts(with: Array("GIF89a".utf8)) {
            format = .gif
            guard readGIF(data) else { return nil }
        } else {
            format = .svg
            guard Self.isSVG(data) else { return nil }
        }
    }

    /// Whether `other` can stand in for this image: same type, size and animation.
    func isEquivalent(to other: OptimizableImage) -> Bool {
        format == other.format && width == other.width && height == other.height && isAnimated == other.isAnimated
    }

    // MARK: PNG

    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private mutating func readPNG(_ data: Data) -> Bool {
        var offset = 8
        var sawPixels = false, isStandardRGB = false, gamma: Int?
        while let length = data.bigEndian(at: offset, bytes: 4), let type = data.ascii(at: offset + 4, count: 4) {
            let body = offset + 8
            guard body + length + 4 <= data.count else { return false }
            if offset == 8 {
                guard type == "IHDR", length == 13 else { return false }
                width = data.bigEndian(at: body, bytes: 4) ?? 0
                height = data.bigEndian(at: body + 4, bytes: 4) ?? 0
            }
            switch type {
            case "IDAT": sawPixels = true
            case "iCCP", "cICP": hasColorProfile = true
            case "sRGB": isStandardRGB = true
            case "gAMA": gamma = data.bigEndian(at: body, bytes: 4)
            // A PNG with an animation header is animated even if it lists a single frame:
            // most PNG tools would drop that header.
            case "acTL": frameCount = max(2, data.bigEndian(at: body, bytes: 4) ?? 2)
            case "eXIf": orientation = Self.orientation(tiff: data.subdata(in: body..<(body + length)))
            case "IEND":
                if let gamma, !isStandardRGB, abs(gamma - 45455) > 500 { hasColorProfile = true }
                return sawPixels && width > 0 && height > 0
            default: break
            }
            offset = body + length + 4
        }
        return false
    }

    // MARK: JPEG

    private mutating func readJPEG(_ data: Data) -> Bool {
        var offset = 2
        var profile = Data()
        while offset + 4 <= data.count {
            guard data[offset] == 0xFF else { return false }
            let marker = data[offset + 1]
            if marker == 0xFF { offset += 1; continue }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { offset += 2; continue }
            guard let length = data.bigEndian(at: offset + 2, bytes: 2), length >= 2, offset + 2 + length <= data.count else { return false }
            let body = offset + 4
            switch marker {
            case 0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF:
                height = data.bigEndian(at: body + 1, bytes: 2) ?? 0
                width = data.bigEndian(at: body + 3, bytes: 2) ?? 0
            case 0xE1 where data.ascii(at: body, count: 4) == "Exif" && length > 8:
                orientation = Self.orientation(tiff: data.subdata(in: (body + 6)..<(offset + 2 + length)))
            case 0xE2 where data.ascii(at: body, count: 11) == "ICC_PROFILE" && length > 16:
                profile.append(data.subdata(in: (body + 14)..<(offset + 2 + length)))
            case 0xDA:
                hasColorProfile = !profile.isEmpty && !Self.isStandardRGB(profile: profile)
                // Without an end marker the download or copy was cut short and part of the picture is missing.
                let pixels = (data.startIndex + offset)..<data.endIndex
                return width > 0 && height > 0 && data.range(of: Data([0xFF, 0xD9]), options: .backwards, in: pixels) != nil
            default: break
            }
            offset += 2 + length
        }
        return false
    }

    /// Reads the ICC profile's own description, for example "sRGB IEC61966-2.1" or "Display P3".
    static func isStandardRGB(profile: Data) -> Bool {
        guard let count = profile.bigEndian(at: 128, bytes: 4), count < 200 else { return false }
        for index in 0..<count {
            let entry = 132 + index * 12
            guard profile.ascii(at: entry, count: 4) == "desc",
                  let start = profile.bigEndian(at: entry + 4, bytes: 4),
                  let length = profile.bigEndian(at: entry + 8, bytes: 4),
                  start + length <= profile.count, length < 4096 else { continue }
            let name = String(decoding: profile.subdata(in: start..<(start + length)).filter { $0 >= 0x20 && $0 < 0x7F }, as: UTF8.self)
            return name.contains("sRGB") && !name.lowercased().contains("linear")
        }
        return false
    }

    // MARK: GIF

    private mutating func readGIF(_ data: Data) -> Bool {
        guard data.count > 13 else { return false }
        width = Int(data[6]) | Int(data[7]) << 8
        height = Int(data[8]) | Int(data[9]) << 8
        func colorTable(_ flags: UInt8) -> Int { flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1) }
        var offset = 13 + colorTable(data[10])
        func skipBlocks() -> Bool {
            while offset < data.count {
                let size = Int(data[offset])
                offset += 1 + size
                if size == 0 { return true }
            }
            return false
        }
        var frames = 0
        while offset < data.count {
            switch data[offset] {
            case 0x21:
                offset += 2
                guard skipBlocks() else { return false }
            case 0x2C:
                guard offset + 10 < data.count else { return false }
                offset += 11 + colorTable(data[offset + 9])
                guard skipBlocks() else { return false }
                frames += 1
            case 0x3B:
                frameCount = frames
                return frames > 0 && width > 0 && height > 0
            default: return false
            }
        }
        return false
    }

    // MARK: SVG

    private static func isSVG(_ data: Data) -> Bool {
        final class RootReader: NSObject, XMLParserDelegate {
            var root: String?
            var depth = 0
            var isComplete = false
            func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
                if root == nil { root = name }
                depth += 1
            }
            func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
                depth -= 1
                if depth == 0 { isComplete = true }
            }
            func parser(_ parser: XMLParser, parseErrorOccurred error: Error) { root = nil }
        }
        guard let first = data.first(where: { ![0x20, 0x09, 0x0A, 0x0D, 0xEF, 0xBB, 0xBF].contains($0) }), first == UInt8(ascii: "<") else { return false }
        let reader = RootReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        return parser.parse() && reader.isComplete && reader.root?.split(separator: ":").last == "svg"
    }

    // MARK: Orientation

    private static func orientation(tiff: Data) -> Int {
        let bigEndian = tiff.ascii(at: 0, count: 2) == "MM"
        guard bigEndian || tiff.ascii(at: 0, count: 2) == "II" else { return 1 }
        func number(_ offset: Int, _ bytes: Int) -> Int? {
            guard offset >= 0, offset + bytes <= tiff.count else { return nil }
            let slice = tiff[offset..<(offset + bytes)]
            return (bigEndian ? Array(slice) : slice.reversed()).reduce(0) { $0 << 8 | Int($1) }
        }
        guard let directory = number(4, 4), let count = number(directory, 2) else { return 1 }
        for index in 0..<count {
            let entry = directory + 2 + index * 12
            guard let tag = number(entry, 2) else { return 1 }
            if tag == 0x0112, let value = number(entry + 8, 2), (1...8).contains(value) { return value }
        }
        return 1
    }

    /// Removing metadata also removes the note that tells viewers to rotate a photo.
    /// This puts back only that note, so the picture still appears the right way up.
    func restoringOrientation(in data: Data) -> Data {
        guard orientation != 1, format == .jpeg || format == .png, let current = OptimizableImage(data: data), current.orientation == 1 else { return data }
        // A big-endian TIFF directory with one entry: tag 0x0112, type SHORT, count 1.
        let tiff: [UInt8] = [0x4D, 0x4D, 0, 42, 0, 0, 0, 8, 0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, UInt8(orientation), 0, 0, 0, 0, 0, 0]
        var addition: [UInt8] = []
        var position = 2
        if format == .jpeg {
            addition += [0xFF, 0xE1, 0, UInt8(tiff.count + 8)]
            addition += Array("Exif".utf8)
            addition += [0, 0]
            addition += tiff
            // Keep the JFIF header first when there is one.
            if data[data.startIndex + 3] == 0xE0, let length = data.bigEndian(at: 4, bytes: 2) { position = 4 + length }
        } else {
            let body = Array("eXIf".utf8) + tiff
            addition += [0, 0, 0, UInt8(tiff.count)]
            addition += body
            withUnsafeBytes(of: Self.crc32(body).bigEndian) { addition += Array($0) }
            position = 8 + 25 // Right after the signature and header.
        }
        var result = data
        result.insert(contentsOf: addition, at: data.startIndex + position)
        return result
    }

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }
}

private extension Data {
    func bigEndian(at offset: Int, bytes: Int) -> Int? {
        guard offset >= 0, offset + bytes <= count else { return nil }
        return self[(startIndex + offset)..<(startIndex + offset + bytes)].reduce(0) { $0 << 8 | Int($1) }
    }

    func ascii(at offset: Int, count length: Int) -> String? {
        guard offset >= 0, offset + length <= count else { return nil }
        return String(decoding: self[(startIndex + offset)..<(startIndex + offset + length)], as: UTF8.self)
    }
}
