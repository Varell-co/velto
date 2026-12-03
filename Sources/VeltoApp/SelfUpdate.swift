import AppKit
import VeltoCore

/// Restarts Velto after its app bundle is replaced on disk. `brew upgrade` asks the app to quit first,
/// but that Apple Event needs the terminal's Automation permission; without it brew installs the new
/// version under the running one, which then misbehaves (menus stop opening) until it is restarted.
@MainActor
enum SelfUpdate {
    /// The executable the process started from. A replaced bundle has a new file here, so a new inode.
    /// Set by `recordLaunch()`: a `static let` would only be read on first use, after the swap.
    private static var launchedInode: UInt64?

    static func recordLaunch() { launchedInode = inode() }

    private static func inode() -> UInt64? {
        guard let path = Bundle.main.executableURL?.path,
              let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    /// Whether an installed bundle now holds a different executable. A file missing mid-install reads as
    /// unchanged; the next check catches it. `swift run` builds have no bundle and are left alone.
    static var isReplaced: Bool {
        guard Bundle.main.bundleIdentifier == Store.bundleID, let launchedInode, let current = inode() else { return false }
        return current != launchedInode
    }

    /// Quits and opens the bundle again once this process is gone. The extra second matters: a new copy
    /// that still sees this one in NSRunningApplication exits at once (see main.swift).
    @discardableResult
    static func relaunchIfReplaced() -> Bool {
        guard isReplaced else { return false }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        var open = ["/usr/bin/open"]
        // A debug copy run with VELTO_HOME keeps its data folder; `open` doesn't pass the environment on.
        if let home = ProcessInfo.processInfo.environment["VELTO_HOME"], !home.isEmpty { open += ["--env", "VELTO_HOME=\(home)"] }
        task.arguments = ["-c", #"pid=$1; shift; while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done; sleep 1; exec "$@""#, "relaunch",
                          String(ProcessInfo.processInfo.processIdentifier)] + open + [Bundle.main.bundlePath]
        do { try task.run() } catch { return false }
        NSApp.terminate(nil)
        return true
    }
}
