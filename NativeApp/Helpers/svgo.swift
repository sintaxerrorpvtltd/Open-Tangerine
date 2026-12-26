import Foundation
import JavaScriptCore

// Command-line wrapper around SVGO: svgo.js (built by scripts/build-optimizers.sh) runs in
// JavaScriptCore. It is a separate process so the app can stop it like the other optimizers.
//   svgo lossless|lossy INPUT OUTPUT

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 4, ["lossless", "lossy"].contains(arguments[1]) else {
    fail("usage: svgo lossless|lossy INPUT OUTPUT")
}
// In the app the script is in Contents/Resources, because Contents/Helpers may hold only signed code.
let folder = URL(fileURLWithPath: arguments[0]).deletingLastPathComponent()
let script = [folder.deletingLastPathComponent().appendingPathComponent("Resources/svgo.js"), folder.appendingPathComponent("svgo.js")]
    .first { FileManager.default.fileExists(atPath: $0.path) }
guard let script else { fail("svgo.js is missing.") }
do {
    guard let context = JSContext() else { fail("JavaScriptCore is unavailable.") }
    context.exceptionHandler = { _, exception in fail(exception?.toString() ?? "SVGO failed.") }
    // SVGO reports ignored plugins through console.
    context.evaluateScript("globalThis.console = { log() {}, warn() {}, error() {} };")
    context.evaluateScript(try String(contentsOf: script, encoding: .utf8), withSourceURL: script)
    let source = try String(contentsOfFile: arguments[2], encoding: .utf8)
    let result = context.objectForKeyedSubscript("optimizeSVG")?.call(withArguments: [source, arguments[1] == "lossy"])
    guard let result, result.isString, let text = result.toString(), !text.isEmpty else { fail("SVGO returned no output.") }
    try Data(text.utf8).write(to: URL(fileURLWithPath: arguments[3]))
} catch {
    fail(error.localizedDescription)
}
