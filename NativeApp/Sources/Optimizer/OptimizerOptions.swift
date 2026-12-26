import Foundation

/// The programs ImageOptim made popular. Each one is tried, and the smallest result wins.
enum OptimizerTool: String, CaseIterable, Codable, Identifiable, Sendable {
    case pngquant, oxipng, pngcrush, pngout, advpng, zopfli
    case guetzli, jpegoptim, jpegtran
    case gifsicle
    case svgo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pngquant: return "pngquant"
        case .oxipng: return "OxiPNG"
        case .pngcrush: return "PNGCrush"
        case .pngout: return "PNGOUT"
        case .advpng: return "AdvPNG"
        case .zopfli: return "Zopfli"
        case .guetzli: return "Guetzli"
        case .jpegoptim: return "JpegOptim"
        case .jpegtran: return "MozJPEG"
        case .gifsicle: return "Gifsicle"
        case .svgo: return "SVGO"
        }
    }

    var executableName: String { self == .zopfli ? "zopflipng" : rawValue }

    var format: OptimizableFormat {
        switch self {
        case .pngquant, .oxipng, .pngcrush, .pngout, .advpng, .zopfli: return .png
        case .guetzli, .jpegoptim, .jpegtran: return .jpeg
        case .gifsicle: return .gif
        case .svgo: return .svg
        }
    }

    var hint: String {
        switch self {
        case .pngquant: return "Reduces colours. Runs only when lossy compression is on."
        case .oxipng: return "Fast lossless PNG compression. The only one that supports animated PNG."
        case .pngcrush: return "Older lossless compressor. Rarely beats OxiPNG."
        case .pngout: return "Proprietary, so not included. Used if you have installed it yourself."
        case .advpng: return "Extra lossless pass. Needs PNG metadata removal."
        case .zopfli: return "Slow, but usually makes the smallest lossless PNG."
        case .guetzli: return "Always lossy, extremely slow and needs a lot of memory. Runs at JPEG quality 80 or more."
        case .jpegoptim: return "Lossless, or lossy down to the JPEG quality you choose."
        case .jpegtran: return "Lossless. Rebuilds the file as a progressive JPEG."
        case .gifsicle: return "Lossless, or lossy down to the GIF quality you choose."
        case .svgo: return "Cleans up SVG code. Lossy mode also merges shapes and rounds paths."
        }
    }

    static let enabledByDefault: Set<OptimizerTool> = [.pngquant, .oxipng, .pngout, .advpng, .zopfli, .jpegoptim, .jpegtran, .gifsicle, .svgo]
}

/// Everything that affects the bytes of an optimized file. Defaults match ImageOptim: lossless.
struct OptimizerOptions: Codable, Equatable, Sendable {
    var level = 4
    var lossy = false
    var jpegQuality = 80
    var pngQuality = 80
    var gifQuality = 80
    var stripPNGMetadata = true
    var stripJPEGMetadata = true
    /// When removing metadata, keep colour profiles that change how the picture looks (such as Display P3).
    var keepColorProfiles = true
    var tools = OptimizerTool.enabledByDefault

    static let levels = 0...6
    static let jpegQualities = 50...99
    static let otherQualities = 40...100

    static func levelTitle(_ level: Int) -> String {
        switch level {
        case ...1: return "Fast"
        case 2...3: return "Normal"
        case 4...5: return "Extra"
        default: return "Insane"
        }
    }

    func strips(_ format: OptimizableFormat) -> Bool {
        switch format {
        case .png: return stripPNGMetadata
        // Guetzli cannot carry metadata over.
        case .jpeg: return stripJPEGMetadata || tools.contains(.guetzli)
        case .gif, .svg: return true
        }
    }

    /// Two runs with the same fingerprint treat a file of this format identically.
    func fingerprint(for format: OptimizableFormat) -> String {
        let enabled = tools.filter { $0.format == format }.map(\.rawValue).sorted().joined(separator: ",")
        let details: String
        switch format {
        case .png: details = "\(level) \(lossy ? pngQuality : 0) \(stripPNGMetadata) \(keepColorProfiles)"
        case .jpeg: details = "\(lossy ? jpegQuality : 0) \(stripJPEGMetadata) \(keepColorProfiles)"
        case .gif: details = "\(level > 1) \(lossy ? gifQuality : 0)"
        case .svg: details = "\(lossy)"
        }
        return "1 \(format.rawValue) \(details) \(enabled)"
    }
}

/// What the user sees in Settings: how to compress, and what to do with the result.
struct OptimizerPreferences: Codable, Equatable, Sendable {
    var options = OptimizerOptions()
    /// Off by default: the original stays untouched and the optimized file is saved next to it.
    var replacesOriginals = false
    var keepsFileAttributes = true
    var keepsDates = false

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        options = (try? values.decode(OptimizerOptions.self, forKey: .options)) ?? OptimizerOptions()
        replacesOriginals = (try? values.decode(Bool.self, forKey: .replacesOriginals)) ?? false
        keepsFileAttributes = (try? values.decode(Bool.self, forKey: .keepsFileAttributes)) ?? true
        keepsDates = (try? values.decode(Bool.self, forKey: .keepsDates)) ?? false
    }

    static let defaultsKey = "optimizerPreferences"

    static func load(from defaults: UserDefaults) -> OptimizerPreferences {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(OptimizerPreferences.self, from: $0) } ?? OptimizerPreferences()
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
