import Combine
import Foundation

/// One row in the Optimize window.
struct OptimizerItem: Identifiable, Equatable {
    enum Status: Equatable {
        case waiting
        case running(OptimizerTool?)
        case optimized
        case unchanged
        case stopped
        case reverted
        case failed(String)

        var isActive: Bool {
            switch self {
            case .waiting, .running: return true
            default: return false
            }
        }
    }

    let id = UUID()
    let source: URL
    var status = Status.waiting
    var originalSize = 0
    var size = 0
    var bestTool: OptimizerTool?
    var isLossy = false
    var warnings: [String] = []
    /// The file we wrote: a copy, or `source` itself after replacing the original.
    var output: OptimizerOutput?
    var passes = 0

    var name: String { source.lastPathComponent }
    /// The best version of the file that exists now.
    var current: URL { output?.url ?? source }
    var savedBytes: Int { max(0, originalSize - size) }
    var savedFraction: Double { originalSize > 0 ? Double(savedBytes) / Double(originalSize) : 0 }
    var toolTitle: String { bestTool?.title ?? "" }

    var statusText: String {
        switch status {
        case .waiting: return "Waiting"
        case let .running(tool): return tool.map { "Running \($0.title)" } ?? "Starting"
        case .unchanged: return warnings.first ?? "Already as small as it can be"
        case .stopped: return "Stopped. The file was not changed."
        case .reverted: return "Back to the original"
        case let .failed(reason): return reason
        case .optimized:
            let place = output?.trashedOriginal == nil ? "Saved as \(current.lastPathComponent)" : "Original moved to the Trash"
            return ([place] + warnings).joined(separator: ". ")
        }
    }
}

struct OptimizerOutput: Equatable, Sendable {
    let url: URL
    /// Hash of what we wrote, to notice when somebody else edits the file afterwards.
    let digest: String
    /// Where the original went if it was replaced.
    let trashedOriginal: URL?
}

struct OptimizerSummary: Equatable {
    var files = 0
    var originalBytes = 0
    var savedBytes = 0
    var averageFraction = 0.0
    var bestFraction = 0.0

    init(_ items: [OptimizerItem]) {
        let finished = items.filter { $0.status == .optimized || $0.status == .unchanged }
        guard !finished.isEmpty else { return }
        files = finished.count
        originalBytes = finished.reduce(0) { $0 + $1.originalSize }
        savedBytes = finished.reduce(0) { $0 + $1.savedBytes }
        averageFraction = finished.reduce(0) { $0 + $1.savedFraction } / Double(files)
        bestFraction = finished.map(\.savedFraction).max() ?? 0
    }

    var overallFraction: Double { originalBytes > 0 ? Double(savedBytes) / Double(originalBytes) : 0 }

    func text(size: (Int) -> String) -> String {
        guard files > 0 else { return "" }
        guard savedBytes > 0 else { return files == 1 ? "This file is already as small as it can be." : "These files are already as small as they can be." }
        var text = "Saved \(size(savedBytes)) out of \(size(originalBytes)). \(Self.percent(overallFraction)) overall"
        if files > 1 { text += ", \(Self.percent(averageFraction)) per file on average (up to \(Self.percent(bestFraction)))" }
        return text
    }

    static func percent(_ fraction: Double) -> String {
        fraction > 0 && fraction < 0.1 ? String(format: "%.1f%%", fraction * 100) : "\(Int((fraction * 100).rounded()))%"
    }
}

/// Reads, optimizes and saves one file. Runs away from the main thread.
struct OptimizerJob: Sendable {
    var engine: OptimizerEngine
    var writer: OptimizerWriter
    var history: OptimizerHistory

    struct Outcome: Sendable {
        var inputSize: Int
        /// Our earlier output for this row is still in place, so its original size still counts.
        var continues = false
        /// What this run saved, if it saved anything.
        var output: OptimizerOutput?
        var size: Int
        var result: OptimizerResult?
    }

    /// `previous` is our own earlier output for this file, which may be overwritten.
    /// `again` continues from that output instead of starting over from the source.
    func run(_ source: URL, previous: OptimizerOutput?, again: Int, preferences: OptimizerPreferences, copiesTo directory: URL,
             onStep: @escaping @Sendable (OptimizerTool) -> Void) async throws -> Outcome {
        let previous = previous.flatMap { writer.isIntact($0) ? $0 : nil }
        let input = again > 0 ? previous?.url ?? source : source
        let values = try? input.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, let size = values?.fileSize else { throw OpenTangerineError.unreadable(input) }
        guard size <= OptimizerEngine.maximumBytes else {
            throw OpenTangerineError.invalidInput("Images can be up to \(OptimizerEngine.maximumBytes / 1_000_000) MB.")
        }
        let data: Data
        do { data = try Data(contentsOf: input) } catch { throw OpenTangerineError.unreadable(input) }
        guard let image = OptimizableImage(data: data) else {
            throw OpenTangerineError.invalidInput("Not a readable PNG, JPEG, GIF or SVG image. The file may be damaged or incomplete.")
        }
        let options = preferences.options
        let key = OptimizerHistory.key(data, options: options, format: image.format)
        var outcome = Outcome(inputSize: data.count, continues: previous != nil, size: data.count)
        if again == 0 {
            if await history.contains(key) { return outcome }
            if previous == nil, !preferences.replacesOriginals, let copy = await existingCopy(of: source, key: key, in: directory, options: options, format: image.format) {
                outcome.output = copy.output
                outcome.size = copy.size
                return outcome
            }
        }

        let result = try await engine.optimize(data, options: options, again: again, onStep: onStep)
        try Task.checkCancellation()
        outcome.result = result
        guard let optimized = result.data else {
            if result.warnings.isEmpty { await history.insert(key) }
            return outcome
        }

        let digest = OptimizerWriter.digest(optimized)
        if let previous, again > 0 || previous.trashedOriginal != nil || !preferences.replacesOriginals {
            try writer.overwrite(previous, with: optimized, keepsDates: preferences.keepsDates)
            outcome.output = OptimizerOutput(url: previous.url, digest: digest, trashedOriginal: previous.trashedOriginal)
        } else if preferences.replacesOriginals {
            let trashed = try writer.replace(source, expecting: data, with: optimized, keepsAttributes: preferences.keepsFileAttributes, keepsDates: preferences.keepsDates)
            outcome.output = OptimizerOutput(url: source, digest: digest, trashedOriginal: trashed)
        } else {
            let copy = try writer.saveCopy(optimized, of: source, in: directory)
            outcome.output = OptimizerOutput(url: copy, digest: digest, trashedOriginal: nil)
            await history.insert("copied " + key)
        }
        outcome.size = optimized.count
        await history.insert(OptimizerHistory.key(optimized, options: options, format: image.format))
        return outcome
    }

    /// Optimizing the same folder again should not leave "photo optimized 2.png" behind.
    private func existingCopy(of source: URL, key: String, in directory: URL, options: OptimizerOptions, format: OptimizableFormat) async -> (output: OptimizerOutput, size: Int)? {
        let url = OptimizerWriter.copyURL(of: source, in: directory)
        guard await history.contains("copied " + key), let data = try? Data(contentsOf: url),
              await history.contains(OptimizerHistory.key(data, options: options, format: format)) else { return nil }
        return (OptimizerOutput(url: url, digest: OptimizerWriter.digest(data), trashedOriginal: nil), data.count)
    }

    /// Removes the result and brings the original back.
    func revert(_ output: OptimizerOutput) async throws {
        if let trashed = output.trashedOriginal {
            try writer.restore(trashed, replacing: output)
        } else {
            try writer.discard(output)
        }
    }
}

/// The list behind the Optimize window.
@MainActor
final class OptimizerSession: ObservableObject {
    @Published private(set) var items: [OptimizerItem] = []

    private let job: OptimizerJob
    private let preferences: () -> OptimizerPreferences
    private let copyDirectory: (URL) -> URL
    private let slots: AsyncSemaphore
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init(job: OptimizerJob, concurrency: Int = ProcessInfo.processInfo.activeProcessorCount,
         preferences: @escaping () -> OptimizerPreferences, copyDirectory: @escaping (URL) -> URL) {
        self.job = job
        self.preferences = preferences
        self.copyDirectory = copyDirectory
        slots = AsyncSemaphore(limit: max(1, concurrency))
    }

    var isBusy: Bool { !tasks.isEmpty }
    var summary: OptimizerSummary { OptimizerSummary(items) }

    /// Adds files and folders and starts on them. Files already in the list start over.
    func add(_ urls: [URL]) async {
        let images = await Task.detached(priority: .userInitiated) { OptimizerScan.images(in: urls) }.value
        for url in images {
            if let existing = items.first(where: { $0.source == url || $0.output?.url == url }) {
                start(existing.id, again: false)
            } else {
                let item = OptimizerItem(source: url)
                items.append(item)
                start(item.id, again: false)
            }
        }
    }

    /// Tries harder on finished files. Lossy compression is not applied a second time.
    func optimizeAgain(_ ids: Set<UUID>) {
        for item in items where ids.contains(item.id) { start(item.id, again: item.passes > 0) }
    }

    func stop(_ ids: Set<UUID>? = nil) {
        for (id, task) in tasks where ids?.contains(id) ?? true { task.cancel() }
    }

    func remove(_ ids: Set<UUID>) {
        stop(ids)
        items.removeAll { ids.contains($0.id) }
    }

    func removeFinished() {
        items.removeAll { !$0.status.isActive }
    }

    func revert(_ ids: Set<UUID>) async {
        for item in items where ids.contains(item.id) && tasks[item.id] == nil {
            guard let output = item.output else { continue }
            do {
                try await job.revert(output)
                update(item.id) {
                    $0.status = .reverted
                    $0.output = nil
                    $0.size = $0.originalSize
                    $0.bestTool = nil
                    $0.isLossy = false
                    $0.passes = 0
                }
            } catch {
                update(item.id) { $0.status = .failed(error.localizedDescription) }
            }
        }
    }

    private func update(_ id: UUID, _ change: (inout OptimizerItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private func start(_ id: UUID, again: Bool) {
        guard tasks[id] == nil, let item = items.first(where: { $0.id == id }) else { return }
        update(id) { $0.status = .waiting }
        let preferences = preferences(), directory = copyDirectory(item.source)
        tasks[id] = Task {
            await slots.wait()
            await run(item, again: again, preferences: preferences, directory: directory)
            await slots.signal()
            tasks[id] = nil
            if tasks.isEmpty {
                objectWillChange.send()
                await job.history.save()
            }
        }
    }

    private func run(_ item: OptimizerItem, again: Bool, preferences: OptimizerPreferences, directory: URL) async {
        let id = item.id
        guard !Task.isCancelled else { return update(id) { $0.status = .stopped } }
        update(id) { $0.status = .running(nil) }
        do {
            let outcome = try await job.run(item.source, previous: item.output, again: again ? item.passes : 0, preferences: preferences, copiesTo: directory) { tool in
                Task { @MainActor [weak self] in
                    self?.update(id) { if case .running = $0.status { $0.status = .running(tool) } }
                }
            }
            update(id) { row in
                row.passes += 1
                if !outcome.continues {
                    row.originalSize = outcome.inputSize
                    row.output = nil
                    row.bestTool = nil
                    row.isLossy = false
                }
                row.warnings = outcome.result?.warnings ?? []
                if let output = outcome.output {
                    row.output = output
                    row.bestTool = outcome.result?.bestTool
                    row.isLossy = row.isLossy || outcome.result?.isLossy == true
                }
                if outcome.output != nil || row.output == nil { row.size = outcome.size }
                row.status = row.output == nil ? .unchanged : .optimized
            }
        } catch {
            update(id) { $0.status = Task.isCancelled ? .stopped : .failed(error.localizedDescription) }
        }
    }
}
