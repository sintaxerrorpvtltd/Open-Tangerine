import CryptoKit
import Foundation

/// Finds images in dropped files and folders, the way ImageOptim does: folders are searched
/// by file extension, while files dropped directly are always tried.
enum OptimizerScan {
    static func images(in urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        var found: [URL] = []
        func add(_ url: URL) {
            let resolved = url.resolvingSymlinksInPath()
            if seen.insert(resolved.path).inserted { found.append(resolved) }
        }
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            guard isDirectory.boolValue else { add(url); continue }
            let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
            let images = (entries?.compactMap { $0 as? URL } ?? []).filter {
                OptimizableFormat.fileExtensions.contains($0.pathExtension.lowercased())
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            }
            images.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }.forEach(add)
        }
        return found
    }
}

/// Remembers files that cannot get any smaller, so optimizing a folder again is instant and
/// lossy compression is never applied twice. Only hashes are stored, never names or paths.
actor OptimizerHistory {
    static let shared = OptimizerHistory(file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Open Tangerine/optimized-files.txt"))

    private let file: URL
    private let limit: Int
    private var order: [String] = []
    private var known: Set<String> = []
    private var loaded = false

    init(file: URL, limit: Int = 20_000) {
        self.file = file
        self.limit = limit
    }

    static func key(_ data: Data, options: OptimizerOptions, format: OptimizableFormat) -> String {
        var hash = SHA256()
        hash.update(data: Data(options.fingerprint(for: format).utf8))
        hash.update(data: data)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func contains(_ key: String) -> Bool {
        load()
        return known.contains(key)
    }

    func insert(_ key: String) {
        load()
        guard known.insert(key).inserted else { return }
        order.append(key)
        if order.count > limit {
            order.prefix(order.count - limit).forEach { known.remove($0) }
            order.removeFirst(order.count - limit)
        }
    }

    func save() {
        guard loaded else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(order.joined(separator: "\n").utf8).write(to: file, options: .atomic)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        order = text.split(separator: "\n").suffix(limit).map(String.init)
        known = Set(order)
    }
}

/// Writes results. Originals are never deleted: they are left alone or moved to the Trash.
struct OptimizerWriter: Sendable {
    /// Moves a file to the Trash and returns where it went.
    var moveToTrash: @Sendable (URL) throws -> URL = { url in
        #if os(macOS)
        var trashed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        guard let trashed else { throw OpenTangerineError.invalidInput("The Trash did not report where \(url.lastPathComponent) went.") }
        return trashed as URL
        #else
        throw OpenTangerineError.invalidInput("There is no Trash on this system.")
        #endif
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the file still holds exactly what we wrote.
    func isIntact(_ output: OptimizerOutput) -> Bool {
        (try? Data(contentsOf: output.url)).map(Self.digest) == output.digest
    }

    static let copySuffix = "optimized"

    /// The name `saveCopy` picks when it is free.
    static func copyURL(of source: URL, in directory: URL) -> URL {
        directory.appendingPathComponent("\(ConversionMatrix.strippedBaseName(source.lastPathComponent)) \(copySuffix).\(source.pathExtension)")
    }

    /// Saves next to the original (or in the chosen output folder) without overwriting anything.
    func saveCopy(_ data: Data, of source: URL, in directory: URL) throws -> URL {
        for _ in 0..<20 {
            let destination = ConversionMatrix.uniqueURL(directory: directory, baseName: ConversionMatrix.strippedBaseName(source.lastPathComponent), suffix: Self.copySuffix, ext: source.pathExtension)
            do {
                try data.write(to: destination, options: .withoutOverwriting)
                return destination
            } catch CocoaError.fileWriteFileExists {
                continue // Another job took the name first.
            }
        }
        throw OpenTangerineError.encodeFailed(source.lastPathComponent)
    }

    /// Replaces our own earlier output, and only if nobody has changed it since.
    func overwrite(_ output: OptimizerOutput, with new: Data, keepsDates: Bool) throws {
        let url = output.url
        try Self.requireWritable(url)
        guard isIntact(output) else { throw Self.changed(url) }
        let staged = try stage(new, attributesOf: url, keepsDates: keepsDates)
        // An atomic swap: the file is always either the old or the new version.
        guard rename(staged.path, url.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: staged)
            throw OpenTangerineError.encodeFailed("\(url.lastPathComponent) (\(reason))")
        }
    }

    /// Moves the original to the Trash and puts the optimized file in its place.
    /// If any step fails, the original is still where it was. Returns its location in the Trash.
    func replace(_ source: URL, expecting old: Data, with new: Data, keepsAttributes: Bool, keepsDates: Bool) throws -> URL {
        try Self.requireWritable(source)
        guard try Data(contentsOf: source) == old else { throw Self.changed(source) }
        let staged = try stage(new, attributesOf: keepsAttributes ? source : nil, keepsDates: keepsDates, datesOf: source)
        let trashed: URL
        do {
            trashed = try moveToTrash(source)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw OpenTangerineError.invalidInput("\(source.lastPathComponent) could not be moved to the Trash, so it was not changed. (\(error.localizedDescription))")
        }
        do {
            try FileManager.default.moveItem(at: staged, to: source)
        } catch {
            try? FileManager.default.moveItem(at: trashed, to: source)
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        return trashed
    }

    /// Undoes `replace`: takes the original back out of the Trash.
    func restore(_ trashed: URL, replacing output: OptimizerOutput) throws {
        let source = output.url
        guard FileManager.default.fileExists(atPath: trashed.path) else {
            throw OpenTangerineError.invalidInput("The original of \(source.lastPathComponent) is no longer in the Trash.")
        }
        guard isIntact(output) else { throw Self.changed(source) }
        let staged = Self.stagingURL(for: source)
        try FileManager.default.moveItem(at: source, to: staged)
        do {
            try FileManager.default.moveItem(at: trashed, to: source)
        } catch {
            try? FileManager.default.moveItem(at: staged, to: source)
            throw error
        }
        try? FileManager.default.removeItem(at: staged)
    }

    /// Undoes `saveCopy`: moves the optimized copy to the Trash.
    func discard(_ output: OptimizerOutput) throws {
        guard isIntact(output) else { throw Self.changed(output.url) }
        _ = try moveToTrash(output.url)
    }

    /// Writes `data` to a hidden file beside `url`. Copying the old file first carries over its
    /// permissions, tags and other attributes.
    private func stage(_ data: Data, attributesOf url: URL?, keepsDates: Bool, datesOf dated: URL? = nil) throws -> URL {
        let fm = FileManager.default
        guard let reference = url ?? dated else { throw OpenTangerineError.encodeFailed("the optimized file") }
        let staged = Self.stagingURL(for: reference)
        do {
            if let url {
                try fm.copyItem(at: url, to: staged)
                let handle = try FileHandle(forWritingTo: staged)
                defer { try? handle.close() }
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: data)
                try handle.synchronize()
            } else {
                try data.write(to: staged, options: .withoutOverwriting)
            }
            guard try Data(contentsOf: staged) == data else { throw OpenTangerineError.encodeFailed(reference.lastPathComponent) }
            if keepsDates {
                let dates = try fm.attributesOfItem(atPath: reference.path).filter { $0.key == .modificationDate || $0.key == .creationDate }
                try fm.setAttributes(dates, ofItemAtPath: staged.path)
            }
            return staged
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }

    private static func stagingURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).optimizing")
    }

    private static func requireWritable(_ url: URL) throws {
        let isLocked = try FileManager.default.attributesOfItem(atPath: url.path)[.immutable] as? Bool ?? false
        guard !isLocked, FileManager.default.isWritableFile(atPath: url.path) else {
            throw OpenTangerineError.invalidInput("\(url.lastPathComponent) is locked or read-only, so it was not changed.")
        }
    }

    private static func changed(_ url: URL) -> OpenTangerineError {
        .invalidInput("\(url.lastPathComponent) was changed by something else, so it was left alone.")
    }
}
