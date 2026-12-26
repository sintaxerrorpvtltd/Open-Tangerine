import SwiftUI

/// The "Optimize" tab in Settings.
struct OptimizerSettings: View {
    @EnvironmentObject private var settings: AppSettings

    private var options: Binding<OptimizerOptions> { $settings.optimizer.options }

    var body: some View {
        Section {
            Toggle("Replace originals", isOn: $settings.optimizer.replacesOriginals)
            Toggle("Keep permissions, tags and other file attributes", isOn: $settings.optimizer.keepsFileAttributes)
                .disabled(!settings.optimizer.replacesOriginals)
            Toggle("Keep creation and modification dates", isOn: $settings.optimizer.keepsDates)
                .disabled(!settings.optimizer.replacesOriginals)
        } header: {
            Text("Saving")
        } footer: {
            Text(Self.savingHint(settings))
        }
        Section {
            Toggle("Lossy compression", isOn: options.lossy)
            quality("JPEG quality", options.jpegQuality, OptimizerOptions.jpegQualities)
            quality("PNG quality", options.pngQuality, OptimizerOptions.otherQualities)
            quality("GIF quality", options.gifQuality, OptimizerOptions.otherQualities)
        } header: {
            Text("Quality")
        } footer: {
            Text(settings.optimizer.options.lossy
                 ? "Files get much smaller, with small changes that are hard to see at 80% and above."
                 : "Lossless: every visible pixel stays the same.")
        }
        Section {
            HStack {
                Text("Optimization level")
                Slider(value: number(options.level), in: 0...6, step: 1)
                Text(OptimizerOptions.levelTitle(settings.optimizer.options.level))
                    .frame(width: 58, alignment: .trailing)
            }
        } footer: {
            Text("Higher levels take longer and mostly help PNG files.")
        }
        Section {
            Toggle("Remove PNG metadata", isOn: options.stripPNGMetadata)
            Toggle("Remove JPEG metadata", isOn: stripJPEGMetadata)
            Toggle("Keep colour profiles that change how a picture looks", isOn: options.keepColorProfiles)
        } header: {
            Text("Metadata")
        } footer: {
            Text("Removes comments, camera details and GPS location. Photos keep their rotation.")
        }
        ForEach(OptimizableFormat.allCases, id: \.self) { format in
            Section("\(format.title) tools") {
                ForEach(OptimizerTool.allCases.filter { $0.format == format }) { tool in
                    toolRow(tool)
                }
            }
        }
    }

    static func savingHint(_ settings: AppSettings) -> String {
        settings.optimizer.replacesOriginals
            ? "Each original moves to the Trash and the optimized file takes its place."
            : "Optimized files are saved as separate copies (\(settings.outputLocation.title.lowercased())), named “photo optimized”."
    }

    private func quality(_ title: String, _ value: Binding<Int>, _ range: ClosedRange<Int>) -> some View {
        HStack {
            Text(title)
            Slider(value: number(value), in: Double(range.lowerBound)...Double(range.upperBound))
            Text("\(value.wrappedValue)%")
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
        }
        .disabled(!settings.optimizer.options.lossy)
    }

    @ViewBuilder private func toolRow(_ tool: OptimizerTool) -> some View {
        let isInstalled = OptimizerToolbox.bundled.paths[tool] != nil
        Toggle(isOn: isEnabled(tool)) {
            Text(isInstalled ? tool.title : "\(tool.title) (not installed)")
            Text(tool.hint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!isInstalled)
    }

    private func number(_ value: Binding<Int>) -> Binding<Double> {
        Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0.rounded()) })
    }

    /// Guetzli cannot keep metadata, so the two choices exclude each other.
    private var stripJPEGMetadata: Binding<Bool> {
        Binding(get: { settings.optimizer.options.stripJPEGMetadata }, set: { isOn in
            settings.optimizer.options.stripJPEGMetadata = isOn
            if !isOn { settings.optimizer.options.tools.remove(.guetzli) }
        })
    }

    private func isEnabled(_ tool: OptimizerTool) -> Binding<Bool> {
        Binding(get: { settings.optimizer.options.tools.contains(tool) }, set: { isOn in
            if isOn {
                settings.optimizer.options.tools.insert(tool)
                if tool == .guetzli { settings.optimizer.options.stripJPEGMetadata = true }
            } else {
                settings.optimizer.options.tools.remove(tool)
            }
        })
    }
}
