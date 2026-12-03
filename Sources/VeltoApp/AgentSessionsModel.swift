import AppKit
import VeltoCore

/// The terminal app a session runs in, found by walking up its process's parents.
struct TerminalApp: Equatable {
    let name: String
    let bundleID: String?
    let pid: Int32
}

/// Polls `claude agents` while the sessions block is enabled and the menu is open. Each poll starts a login
/// shell and the Claude CLI (about 0.1 s CPU, 145 MB), and nothing reads the list while the menu is closed.
/// Polling lives here, not in the view, so redraws don't start it.
@MainActor
final class AgentSessionsModel: ObservableObject {
    static let shared = AgentSessionsModel()
    static let ghosttyID = "com.mitchellh.ghostty"

    @Published private(set) var sessions: [AgentSession] = []
    @Published private(set) var terminals: [String: TerminalApp] = [:]
    @Published private(set) var error: String?
    @Published private(set) var loaded = false
    private var timer: Timer?
    private var loading = false
    private var enabled = false
    private var visible = false

    /// The sessions block is in the menu layout. Off clears the list, so a hidden block keeps nothing around.
    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if !enabled { sessions = []; terminals = [:]; error = nil; loaded = false }
        updatePolling()
    }

    /// The menu opened or closed. Opening refreshes at once; the last list shows until the new one arrives.
    func setVisible(_ visible: Bool) {
        guard visible != self.visible else { return }
        self.visible = visible
        updatePolling()
    }

    private func updatePolling() {
        let poll = enabled && visible
        guard poll != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard poll else { return }
        timer = RunLoopTimer.schedule(interval: 15, repeats: true) { [weak self] in self?.refresh() }
        refresh()
    }

    func refresh() {
        guard timer != nil, !loading else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let found = try await AgentSessions.load()
                guard timer != nil else { return }
                sessions = found
                terminals = Dictionary(uniqueKeysWithValues: found.compactMap { session in
                    session.pid.flatMap(Self.terminal(of:)).map { (session.id, $0) }
                })
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            loaded = true
        }
    }

    /// The nearest parent that is a regular app: Ghostty, Terminal, iTerm, an editor.
    static func terminal(of pid: Int32) -> TerminalApp? {
        var current: Int32? = ProcessTree.parent(of: pid)
        for _ in 0..<20 {
            guard let id = current else { return nil }
            if let app = NSRunningApplication(processIdentifier: id), app.activationPolicy == .regular {
                return TerminalApp(name: app.localizedName ?? "Terminal", bundleID: app.bundleIdentifier, pid: id)
            }
            current = ProcessTree.parent(of: id)
        }
        return nil
    }

    /// Brings the session's terminal to the front. In Ghostty also its tab, matched by the session's tty,
    /// which is unique, unlike tab titles. The app is already running (it is the session's parent), so the
    /// AppleScript can't launch it.
    func focus(_ session: AgentSession) {
        guard let pid = session.pid, let terminal = terminals[session.id] else { return }
        let app = NSRunningApplication(processIdentifier: terminal.pid)
        guard terminal.bundleID == Self.ghosttyID, let tty = ProcessTree.tty(of: pid),
              tty.range(of: #"^/dev/ttys[0-9]+$"#, options: .regularExpression) != nil else {
            app?.activate(options: [])
            return
        }
        let script = """
        tell application id "\(Self.ghosttyID)"
            repeat with t in terminals
                if (tty of t) is "\(tty)" then
                    focus t
                    exit repeat
                end if
            end repeat
            activate
        end tell
        """
        Task {
            // A timeout: one hung osascript must not hold anything up. Without Automation permission the
            // script fails, and the app is at least brought forward.
            let output = try? await Shell.execute(["/usr/bin/osascript", "-e", script], loginShell: false, timeout: 5)
            if output?.status != 0 { app?.activate(options: []) }
        }
    }
}
