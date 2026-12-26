import Foundation

/// Finds the bundled command-line optimizers. Nothing is downloaded at run time.
struct OptimizerToolbox: Sendable {
    let paths: [OptimizerTool: String]

    init(directory: URL) {
        var found: [OptimizerTool: String] = [:]
        for tool in OptimizerTool.allCases {
            let bundled = directory.appendingPathComponent(tool.executableName).path
            if FileManager.default.isExecutableFile(atPath: bundled) {
                found[tool] = bundled
            } else if tool == .pngout {
                found[tool] = Shell.which(tool.executableName)
            }
        }
        paths = found
    }

    static let bundledDirectory: URL = {
        if let override = ProcessInfo.processInfo.environment["OPEN_TANGERINE_OPTIMIZERS_DIR"] {
            return URL(fileURLWithPath: override)
        }
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
    }()

    static let bundled = OptimizerToolbox(directory: bundledDirectory)
}

struct OptimizerResult: Sendable {
    let format: OptimizableFormat
    /// The smaller file, or nil when no tool could improve on the input.
    var data: Data?
    var bestTool: OptimizerTool?
    var isLossy = false
    /// Tools that could not process this file. The others still count.
    var warnings: [String] = []
}

/// Runs ImageOptim's chain of tools: each step starts from the best file so far and its
/// output is accepted only when it is smaller and still describes the same picture.
struct OptimizerEngine: Sendable {
    var toolbox = OptimizerToolbox.bundled
    /// Rewrites an image as an sRGB PNG with no embedded profile. Provided by ImageIO in the app.
    var convertToSRGB: (@Sendable (_ input: URL, _ output: URL) throws -> Void)?
    /// Where each job makes its own private folder for intermediate files.
    var workspace = FileManager.default.temporaryDirectory

    static let maximumBytes = 100_000_000
    static let maximumPixels = 100_000_000

    /// Guetzli can use gigabytes of memory, so only one copy runs at a time.
    fileprivate static let guetzliGate = AsyncSemaphore(limit: 1)

    enum Step: Equatable {
        case pngquant, oxipng, pngcrush, pngout, advpng, zopfli
        case guetzli, jpegoptimLossy, jpegoptim, jpegtran
        case gifsicleLossy, gifsicle, gifsicleInterlaced
        case svgo

        var tool: OptimizerTool {
            switch self {
            case .pngquant: return .pngquant
            case .oxipng: return .oxipng
            case .pngcrush: return .pngcrush
            case .pngout: return .pngout
            case .advpng: return .advpng
            case .zopfli: return .zopfli
            case .guetzli: return .guetzli
            case .jpegoptimLossy, .jpegoptim: return .jpegoptim
            case .jpegtran: return .jpegtran
            case .gifsicleLossy, .gifsicle, .gifsicleInterlaced: return .gifsicle
            case .svgo: return .svgo
            }
        }
    }

    /// `again` is the number of earlier attempts. Repeats try harder but never add another lossy pass.
    func plan(for image: OptimizableImage, options: OptimizerOptions, again: Int = 0) -> [Step] {
        let lossy = options.lossy && again == 0
        var steps: [Step] = []
        switch image.format {
        case .png:
            let level = options.level + again
            if lossy, 31..<100 ~= options.pngQuality { steps.append(.pngquant) }
            steps.append(.oxipng)
            if level >= 2 || !options.tools.contains(.oxipng) { steps.append(.pngcrush) }
            if level >= 4 || !options.tools.contains(.zopfli) { steps.append(.pngout) }
            // AdvPNG always discards metadata.
            if options.stripPNGMetadata { steps.append(.advpng) }
            steps.append(.zopfli)
            // Every other tool would keep only the first frame.
            if image.isAnimated { steps = [.oxipng] }
        case .jpeg:
            if again == 0, options.jpegQuality >= 80 { steps.append(.guetzli) }
            if lossy { steps.append(.jpegoptimLossy) }
            steps += [.jpegoptim, .jpegtran]
        case .gif:
            if lossy, options.gifQuality < 100 { steps.append(.gifsicleLossy) }
            steps.append(.gifsicle)
            if options.level + again > 1 { steps.append(.gifsicleInterlaced) }
        case .svg:
            steps = [.svgo]
        }
        return steps.filter { options.tools.contains($0.tool) && toolbox.paths[$0.tool] != nil }
    }

    func optimize(_ original: Data, options: OptimizerOptions, again: Int = 0, onStep: @Sendable (OptimizerTool) -> Void = { _ in }) async throws -> OptimizerResult {
        guard let image = OptimizableImage(data: original) else {
            throw OpenTangerineError.invalidInput("Not a readable PNG, JPEG, GIF or SVG image. The file may be damaged or incomplete.")
        }
        // A tiny file can claim enormous dimensions and exhaust memory when a tool unpacks it.
        guard image.width * image.height <= Self.maximumPixels else {
            throw OpenTangerineError.invalidInput("Image is \(image.width) × \(image.height) pixels; the limit is \(Self.maximumPixels / 1_000_000) megapixels.")
        }
        let steps = plan(for: image, options: options, again: again)
        guard !steps.isEmpty else {
            let missing = options.tools.contains { $0.format == image.format && $0 != .pngquant && $0 != .guetzli && $0 != .pngout }
            throw OpenTangerineError.invalidInput(missing
                ? "The \(image.format.title) optimizers are missing from this copy of Open Tangerine. Install the app again."
                : "All \(image.format.title) optimizers are turned off in Settings → Optimize.")
        }

        let folder = workspace.appendingPathComponent("OpenTangerine-Optimize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }

        var run = Run(engine: self, folder: folder, image: image, options: options, again: again, best: original, result: OptimizerResult(format: image.format))
        var failures = 0
        for step in steps {
            try Task.checkCancellation()
            if step == .jpegoptimLossy, run.result.bestTool == .guetzli { continue }
            onStep(step.tool)
            do {
                try await run.perform(step)
            } catch {
                try Task.checkCancellation()
                failures += 1
                run.result.warnings.append(error.localizedDescription)
            }
        }
        // If nothing could read the file, that is an error, not "already as small as possible".
        if failures == steps.count, let first = run.result.warnings.first { throw OpenTangerineError.invalidInput(first) }
        return run.result
    }
}

private struct Run {
    let engine: OptimizerEngine
    let folder: URL
    let image: OptimizableImage
    let options: OptimizerOptions
    let again: Int
    var best: Data
    var result: OptimizerResult

    private var level: Int { options.level + again }
    private var strips: Bool { options.strips(image.format) }
    private var isLarge: Bool { best.count > (image.format == .png ? 250_000 : 1_000_000) }
    private var isSmall: Bool { best.count < (image.format == .png ? 2_048 : 10_240) }

    /// OxiPNG replaces a redundant sRGB profile with a tiny marker, so look at the current file.
    private var keepsProfile: Bool {
        options.keepColorProfiles && (OptimizableImage(data: best)?.hasColorProfile ?? true)
    }

    mutating func perform(_ step: OptimizerEngine.Step) async throws {
        let suffix = image.format == .jpeg ? "jpg" : image.format.rawValue
        var input = folder.appendingPathComponent("input.\(suffix)")
        let output = folder.appendingPathComponent("output.\(suffix)")
        try? FileManager.default.removeItem(at: output)
        try best.write(to: input)

        var arguments: [String]
        var edits = false            // the tool changes the file it is given
        var skippedStatuses: Set<Int32> = []
        var limit = best.count - 1   // largest output worth keeping
        var isLossy = false

        switch step {
        case .pngquant:
            isLossy = true
            if image.hasColorProfile {
                // pngquant drops the profile, which would shift the colours, so convert the pixels first.
                // Conversion loses other metadata; leave the file to the lossless tools if that must stay.
                guard strips, let convert = engine.convertToSRGB else { return }
                let converted = folder.appendingPathComponent("srgb.png")
                try convert(input, converted)
                input = converted
            }
            let quality = options.pngQuality
            arguments = ["256", "--skip-if-larger", "-s\(max(1, min(3, 7 - level)))", "--quality", "\(quality)-\(min(100, quality + 20))"]
            if strips { arguments.append("--strip") }
            arguments += ["--output", output.path, "--", input.path]
            skippedStatuses = [98, 99]   // larger than the input, or below the chosen quality

        case .oxipng:
            arguments = ["-o\(max(2, min(6, level)))", "-i0", "-a", "--out", output.path, "--", input.path]
            if strips { arguments.insert(keepsProfile ? "--keep=\(Self.colorChunks),acTL,fcTL,fdAT" : "--strip=safe", at: 0) }

        case .pngcrush:
            arguments = ["-nofilecheck", "-bail", "-blacken", "-reduce", "-cc", "--", input.path, output.path]
            if strips, !keepsProfile { arguments = ["-rem", "alla"] + arguments }
            if isSmall || (level >= 6 && !isLarge) { arguments.insert("-brute", at: 0) }

        case .pngout:
            if strips, keepsProfile { return }
            var speed = level >= 4 ? 0 : 1
            if options.level == 0 && again == 0 { speed = 2 } else if isLarge { speed += 1 }
            arguments = ["-r", "-y", "-q", input.path, output.path]
            if speed > 0 { arguments.insert("-s\(speed)", at: 0) }
            if !strips { arguments.insert("-k1", at: 0) }
            skippedStatuses = [2]        // could not make the file smaller

        case .advpng:
            if keepsProfile { return }
            edits = true
            // Level 4 runs the Zopfli algorithm with no time limit. ZopfliPNG comes next and does the
            // same job with one, so only double up when asked for the extreme level.
            let highest = level >= 6 || !options.tools.contains(.zopfli) ? 4 : 3
            arguments = ["-\(max(1, min(highest, level)))", "-z", "--", output.path]

        case .zopfli:
            var iterations = 3 + 3 * level
            var filters = again > 0 ? "bp" : "0pme"
            if isLarge {
                iterations = 5 + iterations / 3
                if again == 0 { filters = "p" }
            }
            let seconds = Double(min(8 + level * 13, 10 + best.count / 1024)) * (again > 0 ? 1.4 : 0.8)
            arguments = ["--timelimit=\(Int(seconds))", "--iterations=\(iterations)", "--filters=\(filters)", "--lossy_transparent", "-y", input.path, output.path]
            if !strips {
                arguments.insert("--keepchunks=\(Self.colorChunks),tEXt,zTXt,iTXt,eXIf,bKGD,pHYs,sBIT,tIME,oFFs,prVW,mkBF,mkTS,mkBS,mkBT", at: 0)
            } else if keepsProfile {
                arguments.insert("--keepchunks=\(Self.colorChunks)", at: 0)
            }

        case .guetzli:
            isLossy = true
            if let convert = engine.convertToSRGB {
                let converted = folder.appendingPathComponent("srgb.png")
                try convert(input, converted)
                input = converted
            } else if image.hasColorProfile {
                return
            }
            let quality = options.lossy ? max(84, options.jpegQuality) : 95
            arguments = ["--quality", "\(quality)", "--memlimit", isSmall ? "2000" : "6000", input.path, output.path]

        case .jpegoptimLossy, .jpegoptim:
            edits = true
            isLossy = step == .jpegoptimLossy
            arguments = [isLossy ? "--all-progressive" : "--all-normal", "--quiet", "--", output.path]
            if !strips {
                arguments.insert("--strip-none", at: 0)
            } else if keepsProfile {
                arguments = ["--strip-com", "--strip-exif", "--strip-iptc", "--strip-xmp"] + arguments
            } else {
                arguments.insert("--strip-all", at: 0)
            }
            if isLossy {
                arguments.insert("-m\(options.jpegQuality)", at: 0)
                // Recompressing costs quality, so it has to be worth it.
                limit = best.count * 95 / 100
            }

        case .jpegtran:
            arguments = ["-copy", strips ? (keepsProfile ? "icc" : "none") : "all", "-optimize", "-outfile", output.path, input.path]

        case .gifsicleLossy, .gifsicle, .gifsicleInterlaced:
            arguments = ["-o", output.path, step == .gifsicleInterlaced ? "--interlace" : "--no-interlace", "-O3", "--careful",
                         "--no-comments", "--no-names", "--same-delay", "--same-loopcount", "--no-warnings", "--", input.path]
            if step == .gifsicleLossy {
                isLossy = true
                var loss = Int(pow(Double(100 - options.gifQuality), 1.8) / 5)
                if isSmall { loss = 1 + loss / 8 } else if !isLarge { loss = 1 + loss / 2 }
                arguments.insert("--lossy=\(loss)", at: 0)
                limit = best.count * 100 / (105 + (100 - options.gifQuality) / 2)
            }

        case .svgo:
            isLossy = options.lossy
            arguments = [isLossy ? "lossy" : "lossless", input.path, output.path]
        }

        if edits { try best.write(to: output) }
        let status = try await launch(step.tool, arguments, accepting: skippedStatuses.union([0]))
        guard status == 0 else { return }
        guard var candidate = try? Data(contentsOf: output), !candidate.isEmpty else { return }
        if strips { candidate = image.restoringOrientation(in: candidate) }
        guard candidate.count <= limit else { return }
        guard let optimized = OptimizableImage(data: candidate), image.isEquivalent(to: optimized) else {
            throw OpenTangerineError.toolFailed(step.tool.title, "the result did not match the original, so it was discarded.")
        }
        best = candidate
        result.data = candidate
        result.bestTool = step.tool
        result.isLossy = result.isLossy || isLossy
    }

    private static let colorChunks = "cICP,iCCP,sRGB,gAMA,cHRM,mDCV,cLLI"

    private func launch(_ tool: OptimizerTool, _ arguments: [String], accepting statuses: Set<Int32>) async throws -> Int32 {
        guard let path = engine.toolbox.paths[tool] else { return -1 }
        if tool == .guetzli {
            await OptimizerEngine.guetzliGate.wait()
        }
        let outcome: Result<ShellResult, Error>
        do {
            try Task.checkCancellation()
            outcome = .success(try await Shell.run(path, arguments, currentDirectory: folder))
        } catch {
            outcome = .failure(error)
        }
        if tool == .guetzli {
            await OptimizerEngine.guetzliGate.signal()
        }
        try Task.checkCancellation()
        switch outcome {
        case let .success(shell):
            guard statuses.contains(shell.status) else {
                let message = (shell.stderr + "\n" + shell.stdout).split(whereSeparator: \.isNewline).first.map(String.init) ?? "exit code \(shell.status)"
                throw OpenTangerineError.toolFailed(tool.title, String(message.replacingOccurrences(of: folder.path + "/", with: "").prefix(200)))
            }
            return shell.status
        case let .failure(error):
            throw OpenTangerineError.toolFailed(tool.title, error.localizedDescription)
        }
    }
}
