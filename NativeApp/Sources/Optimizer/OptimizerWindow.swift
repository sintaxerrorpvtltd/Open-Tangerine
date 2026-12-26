import AppKit
import SwiftUI

extension OptimizerSession {
    /// The list shown in the Optimize window. It outlives the window, so work continues when it is closed.
    static let shared: OptimizerSession = {
        var engine = OptimizerEngine()
        engine.convertToSRGB = OptimizerColor.convertToSRGB
        return OptimizerSession(
            job: OptimizerJob(engine: engine, writer: OptimizerWriter(), history: .shared),
            preferences: { AppSettings.shared.optimizer },
            copyDirectory: { AppSettings.shared.outputLocation.directory(for: $0) }
        )
    }()
}

@MainActor
final class OptimizerWindow {
    static let shared = OptimizerWindow()

    private var window: NSWindow?

    /// Opens the window and starts on `urls`, which may include folders.
    func show(adding urls: [URL] = []) {
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        guard !urls.isEmpty else { return }
        Task { await OptimizerSession.shared.add(urls) }
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "Choose images or folders to optimize"
        panel.prompt = "Optimize"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.png, .jpeg, .gif, .svg, .folder]
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            let urls = panel.urls
            Task { @MainActor in OptimizerWindow.shared.show(adding: urls) }
        }
    }

    private func makeWindow() -> NSWindow {
        let root = OptimizerView(session: .shared).environmentObject(AppSettings.shared)
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.title = ToolID.optimizeImages.title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 760, height: 480))
        window.minSize = NSSize(width: 620, height: 340)
        window.center()
        window.setFrameAutosaveName("OptimizerWindow")
        return window
    }
}
