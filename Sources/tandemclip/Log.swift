import Foundation

/// Lightweight logging. Verbose output (discovery / handshake / sync tracing) is
/// off by default and enabled with `--verbose`/`-v` or `TANDEMCLIP_VERBOSE=1`.
/// Errors always print.
enum Log {
    private final class VerboseState: @unchecked Sendable {
        let lock = NSLock()
        var value: Bool

        init() {
            if CommandLine.arguments.contains("--verbose") || CommandLine.arguments.contains("-v") {
                value = true
            } else if let env = ProcessInfo.processInfo.environment["TANDEMCLIP_VERBOSE"],
                      env == "1" || env.lowercased() == "true" {
                value = true
            } else {
                value = false
            }
        }
    }

    private static let verboseState = VerboseState()

    /// Enabled by `--verbose`/`-v`, `TANDEMCLIP_VERBOSE=1`, or the in-app setting
    /// (AppController syncs the setting into this at launch and on change).
    static var verbose: Bool {
        get { verboseState.lock.lock(); defer { verboseState.lock.unlock() }; return verboseState.value }
        set { verboseState.lock.lock(); verboseState.value = newValue; verboseState.lock.unlock() }
    }

    /// Traced only in verbose mode. `category` groups related events, e.g.
    /// "discovery", "tls", "sync".
    static func trace(_ category: String, _ message: @autoclosure () -> String) {
        guard verbose else { return }
        NSLog("[tandemclip:%@] %@", category, message())
    }

    /// Always printed.
    static func error(_ message: String) {
        NSLog("[tandemclip:error] %@", message)
    }
}
