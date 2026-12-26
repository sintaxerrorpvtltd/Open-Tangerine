import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// ImageOptim's window: drop images or folders, watch the sizes shrink.
struct OptimizerView: View {
    @ObservedObject var session: OptimizerSession
    @EnvironmentObject private var settings: AppSettings
    @State private var selection: Set<UUID> = []
    @State private var sortOrder: [KeyPathComparator<OptimizerItem>] = []
    @State private var isDropTarget = false
    @State private var preview: URL?

    private var rows: [OptimizerItem] {
        sortOrder.isEmpty ? session.items : session.items.sorted(using: sortOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if session.items.isEmpty {
                    emptyState
                } else {
                    table
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if isDropTarget {
                    RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous)
                        .strokeBorder(Theme.accent, lineWidth: 3)
                        .padding(4)
                        .allowsHitTesting(false)
                }
            }
            Divider()
            footer
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            Task { await session.add(files) }
            return true
        } isTargeted: { isDropTarget = $0 }
        .quickLookPreview($preview, in: rows.map(\.current))
        .tint(Theme.accent)
        .frame(minWidth: 620, minHeight: 340)
    }

    // MARK: Content

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: ToolID.optimizeImages.symbol)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Theme.accent)
            Text("Drop images or folders here")
                .font(.title2.weight(.semibold))
            Text("PNG, JPEG, GIF and SVG files get smaller for the web without looking different.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Choose Images…") { OptimizerWindow.shared.chooseFiles() }
                .controlSize(.large)
        }
        .padding(30)
    }

    private var table: some View {
        columns
            .contextMenu(forSelectionType: UUID.self) { ids in
                if !ids.isEmpty { menu(for: ids) }
            } primaryAction: { ids in
                FileAction.reveal.run(urls(for: ids))
            }
            .onDeleteCommand { remove(selection) }
            .onKeyPress(.space) {
                preview = urls(for: selection).first
                return .handled
            }
    }

    private var columns: some View {
        Table(of: OptimizerItem.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("") { (item: OptimizerItem) in
                OptimizerStatusIcon(item: item)
            }
            .width(22)
            TableColumn("File", value: \.name) { (item: OptimizerItem) in
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.source.path)
            }
            .width(min: 160, ideal: 260)
            TableColumn("Size", value: \.size) { (item: OptimizerItem) in
                Text(Self.bytes(item.size)).monospacedDigit()
            }
            .width(min: 70, ideal: 80)
            TableColumn("Original", value: \.originalSize) { (item: OptimizerItem) in
                Text(Self.bytes(item.originalSize)).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 80)
            TableColumn("Savings", value: \.savedFraction) { (item: OptimizerItem) in
                Text(item.savedBytes > 0 ? OptimizerSummary.percent(item.savedFraction) : "")
                    .monospacedDigit()
                    .fontWeight(.semibold)
            }
            .width(min: 60, ideal: 70)
            TableColumn("Best tool", value: \.toolTitle) { (item: OptimizerItem) in
                Text(item.isLossy ? "\(item.toolTitle) (lossy)" : item.toolTitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .width(min: 90, ideal: 130)
        } rows: {
            ForEach(rows) { (item: OptimizerItem) in
                TableRow(item)
                    .itemProvider { NSItemProvider(contentsOf: item.current) }
            }
        }
    }

    @ViewBuilder private func menu(for ids: Set<UUID>) -> some View {
        let items = session.items.filter { ids.contains($0.id) }
        Button("Show in Finder") { FileAction.reveal.run(urls(for: ids)) }
        Button("Quick Look") { preview = urls(for: ids).first }
        Divider()
        Button("Copy Files") { FileAction.copy.run(urls(for: ids)) }
        Button("Copy as Data URL") { copyDataURLs(items) }
        Divider()
        Button("Optimize Again") { session.optimizeAgain(ids) }
            .disabled(items.allSatisfy(\.status.isActive))
        if items.contains(where: \.status.isActive) {
            Button("Stop") { session.stop(ids) }
        }
        Button(items.contains { $0.output?.trashedOriginal != nil } ? "Revert to Original" : "Move Optimized Copy to Trash") {
            Task { await session.revert(ids) }
        }
        .disabled(!items.contains { $0.output != nil && !$0.status.isActive })
        Divider()
        Button("Remove from List") { remove(ids) }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if session.isBusy { ProgressView().controlSize(.small) }
                Text(statusText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(statusText)
                Spacer(minLength: 0)
            }
            HStack(spacing: 16) {
                Button("Add…", systemImage: "plus") { OptimizerWindow.shared.chooseFiles() }
                Toggle("Lossy", isOn: $settings.optimizer.options.lossy)
                    .help("Make files much smaller by slightly lowering quality. Set the quality in Settings → Optimize.")
                Toggle("Replace originals", isOn: $settings.optimizer.replacesOriginals)
                    .help(OptimizerSettings.savingHint(settings))
                Spacer(minLength: 0)
                if session.items.contains(where: { !$0.status.isActive }) {
                    Button("Clear") {
                        session.removeFinished()
                        selection = []
                    }
                    .help("Remove finished files from this list. The files themselves stay.")
                }
                if session.isBusy {
                    Button("Stop") { session.stop() }
                } else {
                    Button("Again") { session.optimizeAgain(selection.isEmpty ? Set(session.items.map(\.id)) : selection) }
                        .disabled(session.items.isEmpty)
                        .help("Try harder on the selected files, or on all of them.")
                }
            }
            .toggleStyle(.checkbox)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var statusText: String {
        if selection.count == 1, let item = session.items.first(where: { selection.contains($0.id) }) {
            return "\(item.name): \(item.statusText)"
        }
        let summary = session.summary.text(size: Self.bytes)
        guard session.isBusy else { return summary.isEmpty ? "Originals are never deleted. \(OptimizerSettings.savingHint(settings))" : summary }
        let remaining = session.items.filter(\.status.isActive).count
        return "Optimizing \(remaining) file\(remaining == 1 ? "" : "s")… \(summary)"
    }

    // MARK: Actions

    nonisolated private static func bytes(_ count: Int) -> String {
        count > 0 ? FileSizeFormatter.string(Int64(count)) : ""
    }

    private func urls(for ids: Set<UUID>) -> [URL] {
        rows.filter { ids.contains($0.id) }.map(\.current)
    }

    private func remove(_ ids: Set<UUID>) {
        session.remove(ids)
        selection.subtract(ids)
    }

    /// Text that can be pasted straight into HTML or CSS.
    private func copyDataURLs(_ items: [OptimizerItem]) {
        let text = items.compactMap { item -> String? in
            guard let data = try? Data(contentsOf: item.current), let image = OptimizableImage(data: data) else { return nil }
            return "data:\(image.format.mimeType);base64,\(data.base64EncodedString())"
        }
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text.joined(separator: "\n"), forType: .string)
    }
}

private struct OptimizerStatusIcon: View {
    let item: OptimizerItem

    var body: some View {
        Group {
            if case .running = item.status {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: symbol).foregroundStyle(color)
            }
        }
        .frame(width: 16, height: 16)
        .help(item.statusText)
        .accessibilityLabel(item.statusText)
    }

    private var symbol: String {
        switch item.status {
        case .waiting, .running: return "clock"
        case .optimized: return item.warnings.isEmpty ? "checkmark.circle.fill" : "checkmark.circle"
        case .unchanged: return "equal.circle"
        case .stopped: return "stop.circle"
        case .reverted: return "arrow.uturn.backward.circle"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        switch item.status {
        case .optimized: return .green
        case .failed: return .orange
        default: return .secondary
        }
    }
}
