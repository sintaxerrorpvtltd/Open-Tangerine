import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// Runs the real optimizers on generated fixtures. `scripts/test.sh` builds the tools and
/// points OPEN_TANGERINE_OPTIMIZERS_DIR at them.
@main struct OptimizerTests {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var failures = 0
    static let fm = FileManager.default
    static let fixtures = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("NativeApp/Tests/Fixtures/Optimizer")
    static let root = fm.temporaryDirectory.appendingPathComponent("OptimizerTests-\(UUID().uuidString)")

    static let engine: OptimizerEngine = {
        var engine = OptimizerEngine()
        engine.workspace = root.appendingPathComponent("work")
        #if os(macOS)
        engine.convertToSRGB = OptimizerColor.convertToSRGB
        #endif
        return engine
    }()

    static func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        let line = "\(condition ? "PASS" : "FAIL") \(name)\(condition ? "" : " " + detail())"
        lock.withLock {
            print(line)
            if !condition { failures += 1 }
        }
    }

    static func fixture(_ name: String) throws -> Data { try Data(contentsOf: fixtures.appendingPathComponent(name)) }

    static func message(_ body: () async throws -> Void) async -> String? {
        do { try await body(); return nil } catch { return error.localizedDescription }
    }

    static func fast(_ change: (inout OptimizerOptions) -> Void = { _ in }) -> OptimizerOptions {
        var options = OptimizerOptions()
        options.level = 1
        change(&options)
        return options
    }

    /// Stands in for the Trash, so tests never touch the real one.
    static func writer(trash: URL) -> OptimizerWriter {
        OptimizerWriter { url in
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            let destination = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
    }

    static func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func files(in folder: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    static func contains(_ data: Data?, _ text: String) -> Bool { data?.range(of: Data(text.utf8)) != nil }

    static func main() async throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try inspection()
        try planning()
        // These do not share files, so they can run side by side.
        async let compressed: Void = compression()
        async let limits: Void = problems()
        async let saved: Void = saving()
        async let listed: Void = session()
        _ = try await (compressed, limits, saved, listed)
        let leftovers = files(in: engine.workspace)
        check(leftovers.isEmpty, "removes its temporary files", "\(leftovers)")
        print(failures == 0 ? "Optimizer: all passed" : "Optimizer: \(failures) failed")
        if failures > 0 { exit(1) }
    }

    // MARK: Reading images

    static func inspection() throws {
        let expected: [(String, OptimizableFormat, Int, Int, Int, Bool, Bool)] = [
            ("rotated.jpg", .jpeg, 320, 200, 6, false, false), ("wide.jpg", .jpeg, 160, 120, 1, true, false),
            ("interface.png", .png, 240, 160, 1, false, false), ("wide.png", .png, 240, 160, 1, true, false),
            ("rotated.png", .png, 60, 40, 8, false, false), ("animated.png", .png, 120, 80, 1, false, true),
            ("animated.gif", .gif, 120, 80, 1, false, true), ("drawing.svg", .svg, 0, 0, 1, false, false),
        ]
        for (name, format, width, height, orientation, profile, animated) in expected {
            let data = try fixture(name)
            let image = OptimizableImage(data: data)
            check(image?.format == format && image?.width == width && image?.height == height && image?.orientation == orientation
                && image?.hasColorProfile == profile && image?.isAnimated == animated, "reads \(name)", "\(String(describing: image))")
            var survived = 0
            for length in stride(from: 0, to: data.count, by: max(1, data.count / 200)) where OptimizableImage(data: data.prefix(length)) != nil { survived += 1 }
            check(survived == 0, "rejects truncated \(name)", "\(survived) prefixes")
        }
        check(OptimizableImage(data: Data("hello".utf8)) == nil && OptimizableImage(data: Data()) == nil
            && OptimizableImage(data: Data("<html><svg/></html>".utf8)) == nil, "rejects files that are not images")
        let slice = (Data([1, 2, 3]) + (try fixture("rotated.png"))).dropFirst(3)
        check(OptimizableImage(data: slice)?.orientation == 8, "reads data that does not start at index zero")
    }

    // MARK: Choosing tools

    static func planning() throws {
        let missing = OptimizerTool.allCases.filter { engine.toolbox.paths[$0] == nil && $0 != .pngout }
        check(missing.isEmpty, "every bundled tool is present", missing.map(\.title).joined(separator: ", "))
        let png = OptimizableImage(data: try fixture("interface.png"))!, jpeg = OptimizableImage(data: try fixture("wide.jpg"))!
        let gif = OptimizableImage(data: try fixture("animated.gif"))!, animated = OptimizableImage(data: try fixture("animated.png"))!
        var options = OptimizerOptions()
        func plan(_ image: OptimizableImage, again: Int = 0) -> [OptimizerEngine.Step] {
            engine.plan(for: image, options: options, again: again).filter { $0 != .pngout }
        }
        check(plan(png) == [.oxipng, .advpng, .zopfli] && plan(jpeg) == [.jpegoptim, .jpegtran] && plan(gif) == [.gifsicle, .gifsicleInterlaced], "defaults are lossless")
        check(plan(animated) == [.oxipng], "animated PNG uses only OxiPNG")
        options.lossy = true
        check(plan(png).first == .pngquant && plan(jpeg).first == .jpegoptimLossy && plan(gif).first == .gifsicleLossy, "lossy steps come first")
        check(!plan(png, again: 1).contains(.pngquant) && !plan(jpeg, again: 1).contains(.jpegoptimLossy) && !plan(gif, again: 1).contains(.gifsicleLossy), "trying again never repeats lossy steps")
        check(plan(animated) == [.oxipng], "animated PNG is never quantized")
        options.stripPNGMetadata = false
        check(!plan(png).contains(.advpng), "AdvPNG is skipped when PNG metadata must stay")
        options.pngQuality = 100
        check(!plan(png).contains(.pngquant), "PNG quality 100 is lossless")

        let encoded = try JSONEncoder().encode(OptimizerPreferences())
        check(try JSONDecoder().decode(OptimizerPreferences.self, from: encoded) == OptimizerPreferences(), "preferences survive a round trip")
        check(try JSONDecoder().decode(OptimizerPreferences.self, from: Data("{\"keepsDates\":true}".utf8)).keepsDates, "older preferences still load")
        check(!OptimizerPreferences().options.lossy && !OptimizerPreferences().replacesOriginals, "defaults keep quality and originals")
    }

    // MARK: Compressing

    static func compression() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for name in ["rotated.jpg", "wide.jpg", "interface.png", "wide.png", "rotated.png", "animated.png", "animated.gif", "drawing.svg"] {
                group.addTask { try await compress(name) }
            }
            try await group.waitForAll()
        }

        let keep = fast { $0.stripPNGMetadata = false; $0.stripJPEGMetadata = false }
        let keptPhoto = try await engine.optimize(try fixture("rotated.jpg"), options: keep).data
        check(contains(keptPhoto, "FixtureCam") && contains(keptPhoto, "ICC_PROFILE"), "JPEG metadata stays when asked")
        check(contains(try await engine.optimize(try fixture("interface.png"), options: keep).data, "FixtureNote"), "PNG metadata stays when asked")
        let plain = try await engine.optimize(try fixture("wide.png"), options: fast { $0.keepColorProfiles = false }).data
        check(plain.flatMap { OptimizableImage(data: $0) }?.hasColorProfile == false, "colour profiles can be removed on request")

        let everything = fast { $0.level = 6; $0.tools = Set(OptimizerTool.allCases) }
        let thorough = try await engine.optimize(try fixture("rotated.png"), options: everything)
        check(thorough.data != nil && thorough.warnings.isEmpty, "all PNG tools run at the highest level", "\(thorough.warnings)")
        let guetzli = try await engine.optimize(try fixture("rotated.jpg"), options: everything)
        check(guetzli.isLossy && guetzli.data.flatMap { OptimizableImage(data: $0) }?.orientation == 6, "Guetzli keeps the photo upright", "\(guetzli.bestTool?.title ?? "none") \(guetzli.warnings)")
    }

    // MARK: Refusing

    static func problems() async throws {
        let small = try await engine.optimize(try fixture("interface.png"), options: fast()).data!
        let repeated = try await engine.optimize(small, options: fast())
        check(repeated.data == nil && repeated.warnings.isEmpty, "an optimized file is left alone", "\(repeated.data?.count ?? 0) of \(small.count)")

        let text = await message { _ = try await engine.optimize(Data("not an image".utf8), options: fast()) }
        check(text?.contains("Not a readable") == true, "explains files that are not images", text ?? "no error")
        let off = await message { _ = try await engine.optimize(try fixture("animated.gif"), options: fast { $0.tools.remove(.gifsicle) }) }
        check(off?.contains("turned off in Settings") == true, "explains disabled tools", off ?? "no error")
        var empty = engine
        empty.toolbox = OptimizerToolbox(directory: root)
        let bare = empty
        let absent = await message { _ = try await bare.optimize(try fixture("animated.gif"), options: fast()) }
        check(absent?.contains("missing") == true, "explains missing tools", absent ?? "no error")
        let broken = try fixture("rotated.jpg")
        let damaged = await message { _ = try await engine.optimize(broken.prefix(broken.count / 2), options: fast()) }
        check(damaged != nil, "reports a damaged photo instead of saving it", "no error")

        var bomb = try fixture("interface.png")
        bomb.replaceSubrange(16..<24, with: [0, 1, 0, 0, 0, 1, 0, 0]) // 65536 × 65536
        let claimed = bomb
        let huge = await message { _ = try await engine.optimize(claimed, options: fast()) }
        check(huge?.contains("megapixels") == true, "refuses images that would exhaust memory", huge ?? "no error")

        // A tool that writes a different picture must not win, however small its output is.
        let fake = try folder("fake tools")
        let impostor = fake.appendingPathComponent("oxipng")
        try "#!/bin/sh\nfor a; do case \"$p\" in --out) cp '\(fixtures.path)/rotated.png' \"$a\";; esac; p=$a; done\n".write(to: impostor, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: impostor.path)
        var tricked = engine
        tricked.toolbox = OptimizerToolbox(directory: fake)
        let victim = tricked
        let mismatch = await message { _ = try await victim.optimize(try enlarged(try fixture("interface.png")), options: fast { $0.tools = [.oxipng] }) }
        check(mismatch?.contains("did not match the original") == true, "discards output that is not the same picture", mismatch ?? "accepted")

        // Stop must end a running tool quickly.
        try "#!/bin/sh\nexec sleep 30\n".write(to: impostor, atomically: true, encoding: .utf8)
        let started = Date()
        let task = Task { try await victim.optimize(try fixture("interface.png"), options: fast { $0.tools = [.oxipng] }) }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        let cancelled = await message { _ = try await task.value }
        check(cancelled != nil && Date().timeIntervalSince(started) < 10, "stops a running tool", "\(Date().timeIntervalSince(started)) s")
    }

    static func compress(_ name: String) async throws {
        let data = try fixture(name)
        let before = OptimizableImage(data: data)!
        let result = try await engine.optimize(data, options: fast())
        let after = result.data.flatMap { OptimizableImage(data: $0) }
        print("     \(name): \(data.count) -> \(result.data?.count ?? data.count) with \(result.bestTool?.title ?? "nothing") \(result.warnings)")
        check((result.data?.count ?? .max) < data.count && result.warnings.isEmpty && !result.isLossy, "\(name) gets smaller without loss")
        check(after == before || (after?.isEquivalent(to: before) == true && before.isAnimated && after?.frameCount == before.frameCount), "\(name) keeps size, rotation, animation and colour profile", "\(String(describing: after))")
        #if canImport(ImageIO)
        if before.format != .svg { check(looksSame(data, result.data!), "\(name) keeps every pixel") }
        #endif
        check(!contains(result.data, "FixtureCam") && !contains(result.data, "FixtureNote"), "\(name) loses private metadata")
        let lossy = try await engine.optimize(data, options: fast { $0.lossy = true; $0.jpegQuality = 60; $0.pngQuality = 60; $0.gifQuality = 60 })
        check(lossy.data?.count ?? .max <= result.data?.count ?? 0 && lossy.data.flatMap { OptimizableImage(data: $0) }?.isEquivalent(to: before) == true, "\(name) lossy is at least as small", "\(lossy.data?.count ?? -1)")
    }

    /// Pads a PNG with a large ignorable chunk so that any other picture is smaller.
    static func enlarged(_ png: Data) throws -> Data {
        var data = png
        data.insert(contentsOf: [0, 1, 0, 0] + Array("teSt".utf8) + [UInt8](repeating: 0, count: 65536 + 4), at: 33)
        return data
    }

    #if canImport(ImageIO)
    /// Dropping a redundant sRGB profile can round a value differently, so allow a difference of 2 in 255.
    static func looksSame(_ a: Data, _ b: Data) -> Bool {
        let first = pixels(a), second = pixels(b)
        guard !first.isEmpty, first.count == second.count else { return false }
        return zip(first, second).allSatisfy { frames in
            frames.0.count == frames.1.count && zip(frames.0, frames.1).allSatisfy { abs(Int($0) - Int($1)) <= 2 }
        }
    }

    /// Draws every frame, turned the way a viewer would show it, into sRGB.
    static func pixels(_ data: Data) -> [[UInt8]] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
        return (0..<CGImageSourceGetCount(source)).compactMap { index in
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 4096] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { return nil }
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            bytes.withUnsafeMutableBytes { buffer in
                let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return bytes
        }
    }
    #endif

    // MARK: Saving

    static func saving() async throws {
        let work = try folder("saving"), trash = root.appendingPathComponent("trash")
        let writer = writer(trash: trash)
        let old = Data("original".utf8), new = Data("small".utf8)
        let source = work.appendingPathComponent("photo.png")
        try old.write(to: source)
        let first = try writer.saveCopy(new, of: source, in: work), second = try writer.saveCopy(new, of: source, in: work)
        check(first.lastPathComponent == "photo optimized.png" && second.lastPathComponent == "photo optimized 2.png", "copies never overwrite each other")
        check(try Data(contentsOf: source) == old, "saving a copy leaves the original alone")

        let date = Date(timeIntervalSince1970: 1_000_000_000)
        try fm.setAttributes([.posixPermissions: 0o640, .modificationDate: date], ofItemAtPath: source.path)
        let trashed = try writer.replace(source, expecting: old, with: new, keepsAttributes: true, keepsDates: true)
        let attributes = try fm.attributesOfItem(atPath: source.path)
        check(try Data(contentsOf: source) == new && Data(contentsOf: trashed) == old, "replacing puts the original in the Trash")
        check((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o640 && attributes[.modificationDate] as? Date == date, "replacing keeps permissions and dates", "\(attributes)")
        let output = OptimizerOutput(url: source, digest: OptimizerWriter.digest(new), trashedOriginal: trashed)
        try writer.overwrite(output, with: Data("tiny".utf8), keepsDates: false)
        check(try Data(contentsOf: source) == Data("tiny".utf8), "a second pass updates the same file")
        let stale = await message { try writer.restore(trashed, replacing: output) }
        check(try stale != nil && Data(contentsOf: source) == Data("tiny".utf8), "revert refuses to discard someone else's changes")
        try writer.restore(trashed, replacing: OptimizerOutput(url: source, digest: OptimizerWriter.digest(Data("tiny".utf8)), trashedOriginal: trashed))
        check(try Data(contentsOf: source) == old && !fm.fileExists(atPath: trashed.path), "revert brings the original back")

        let changed = await message { _ = try writer.replace(source, expecting: new, with: new, keepsAttributes: true, keepsDates: false) }
        check(try changed?.contains("changed by something else") == true && Data(contentsOf: source) == old, "never replaces a file that changed meanwhile")
        let noTrash = OptimizerWriter { _ in throw CocoaError(.featureUnsupported) }
        let refused = await message { _ = try noTrash.replace(source, expecting: old, with: new, keepsAttributes: true, keepsDates: false) }
        check(try refused?.contains("not changed") == true && Data(contentsOf: source) == old, "without a Trash the original stays", refused ?? "no error")
        try fm.setAttributes([.posixPermissions: 0o440], ofItemAtPath: source.path)
        if !fm.isWritableFile(atPath: source.path) { // Root can always write.
            let locked = await message { _ = try writer.replace(source, expecting: old, with: new, keepsAttributes: true, keepsDates: false) }
            check(locked?.contains("read-only") == true, "respects read-only files", locked ?? "no error")
        }
        check(files(in: work) == ["photo optimized 2.png", "photo optimized.png", "photo.png"], "leaves no temporary files behind", "\(files(in: work))")

        let store = root.appendingPathComponent("history/seen.txt")
        let history = OptimizerHistory(file: store, limit: 2)
        for key in ["a", "b", "c", "c"] { await history.insert(key) }
        await history.save()
        let reloaded = OptimizerHistory(file: store, limit: 2)
        let known = await [reloaded.contains("a"), reloaded.contains("b"), reloaded.contains("c")]
        check(known == [false, true, true], "history is saved and bounded", "\(known)")
        let png = OptimizerHistory.key(old, options: OptimizerOptions(), format: .png)
        check(png != OptimizerHistory.key(old, options: fast(), format: .png) && png != OptimizerHistory.key(new, options: OptimizerOptions(), format: .png)
            && OptimizerHistory.key(old, options: OptimizerOptions(), format: .svg) == OptimizerHistory.key(old, options: fast(), format: .svg), "history notices only relevant changes")
    }

    // MARK: The window's list

    @MainActor static func session() async throws {
        let work = try folder("site"), nested = try folder("site/images"), trash = root.appendingPathComponent("trash 2")
        for name in ["interface.png", "drawing.svg"] { try fm.copyItem(at: fixtures.appendingPathComponent(name), to: work.appendingPathComponent(name)) }
        try fm.copyItem(at: fixtures.appendingPathComponent("rotated.jpg"), to: nested.appendingPathComponent("Rotated.JPG"))
        try Data("notes".utf8).write(to: work.appendingPathComponent("notes.txt"))
        try Data("notes".utf8).write(to: work.appendingPathComponent(".hidden.png"))
        check(OptimizerScan.images(in: [work, work.appendingPathComponent("interface.png")]).map(\.lastPathComponent).sorted() == ["Rotated.JPG", "drawing.svg", "interface.png"], "folders are searched for images only", "\(OptimizerScan.images(in: [work]))")

        var preferences = OptimizerPreferences()
        preferences.options = fast()
        let job = OptimizerJob(engine: engine, writer: writer(trash: trash), history: OptimizerHistory(file: root.appendingPathComponent("history/session.txt")))
        func makeSession() -> OptimizerSession {
            OptimizerSession(job: job, concurrency: 2, preferences: { preferences }, copyDirectory: { $0.deletingLastPathComponent() })
        }
        func finish(_ session: OptimizerSession) async throws { while session.isBusy { try await Task.sleep(nanoseconds: 20_000_000) } }

        let first = makeSession()
        await first.add([work, work.appendingPathComponent("notes.txt")])
        try await finish(first)
        check(first.items.count == 4 && first.items.filter { $0.status == .optimized && $0.savedBytes > 0 && $0.bestTool != nil }.count == 3, "optimizes a folder", "\(first.items.map(\.status))")
        if case .failed = first.items.first(where: { $0.name == "notes.txt" })?.status { check(true, "marks a file that is not an image") } else { check(false, "marks a file that is not an image") }
        check(files(in: work) == [".hidden.png", "drawing optimized.svg", "drawing.svg", "images", "interface optimized.png", "interface.png", "notes.txt"] && files(in: nested) == ["Rotated optimized.JPG", "Rotated.JPG"], "saves copies beside the originals", "\(files(in: work))")
        check(try fixture("interface.png") == Data(contentsOf: work.appendingPathComponent("interface.png")), "originals are untouched by default")
        let summary = first.summary
        check(summary.files == 3 && summary.savedBytes == first.items.reduce(0) { $0 + $1.savedBytes }, "adds up the savings")
        print("     " + summary.text { "\($0) bytes" })

        let before = files(in: work)
        await first.add([work])
        try await finish(first)
        let second = makeSession()
        await second.add([work])
        try await finish(second)
        check(files(in: work) == before && files(in: nested).count == 2, "optimizing the folder again makes no duplicates", "\(files(in: work))")
        check(second.items.allSatisfy { !$0.status.isActive } && second.summary.savedBytes >= summary.savedBytes, "finds its earlier results", "\(second.items.map { "\($0.name) \($0.status)" })")

        let png = first.items.first { $0.name == "interface.png" }!
        first.optimizeAgain([png.id])
        try await finish(first)
        let again = first.items.first { $0.id == png.id }!
        check(again.status == .optimized && again.size <= png.size && again.originalSize == png.originalSize, "trying again keeps the best result", "\(again)")
        await first.revert(Set(first.items.map(\.id)))
        check(files(in: work) == [".hidden.png", "drawing.svg", "images", "interface.png", "notes.txt"], "revert removes the copies", "\(files(in: work)) \(first.items.map(\.status))")

        preferences.replacesOriginals = true
        let third = makeSession()
        await third.add([work.appendingPathComponent("interface.png")])
        try await finish(third)
        let replaced = try Data(contentsOf: work.appendingPathComponent("interface.png"))
        check(try replaced.count == third.items[0].size && third.items[0].originalSize == fixture("interface.png").count, "replaces the original when asked", "\(third.items)")
        await third.add([work.appendingPathComponent("interface.png")])
        try await finish(third)
        check(third.items.count == 1 && third.items[0].status == .optimized && third.items[0].savedBytes > 0, "adding a finished file again keeps its savings", "\(third.items)")
        await third.revert([third.items[0].id])
        check(try third.items[0].status == .reverted && Data(contentsOf: work.appendingPathComponent("interface.png")) == fixture("interface.png"), "revert restores the replaced original", "\(third.items)")

        preferences.options.level = 6
        third.optimizeAgain([third.items[0].id])
        try await Task.sleep(nanoseconds: 50_000_000)
        third.stop()
        try await finish(third)
        check(try third.items[0].status == .stopped && Data(contentsOf: work.appendingPathComponent("interface.png")) == fixture("interface.png"), "Stop leaves the file alone", "\(third.items)")
        third.removeFinished()
        check(third.items.isEmpty && third.summary == OptimizerSummary([]), "clears finished files")
        check(OptimizerSummary.percent(0.051) == "5.1%" && OptimizerSummary.percent(0.42) == "42%" && OptimizerSummary.percent(0) == "0%", "formats percentages")
    }
}
