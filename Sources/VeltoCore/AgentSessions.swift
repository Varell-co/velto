import Darwin
import Foundation

/// A block of the menu's top level. `Config.menuBlocks` lists the shown ones in order; a block left out is hidden.
public enum MenuBlock: String, Codable, CaseIterable, Sendable {
    case sources, sessions

    public var label: String {
        switch self {
        case .sources: "Sources"
        case .sessions: "Agent sessions"
        }
    }

    public static let defaultLayout: [MenuBlock] = [.sources]

    /// Each block once, in the given order. An empty layout falls back to sources, so the menu is never blank.
    public static func normalized(_ blocks: [MenuBlock]) -> [MenuBlock] {
        var seen = Set<MenuBlock>()
        let unique = blocks.filter { seen.insert($0).inserted }
        return unique.isEmpty ? defaultLayout : unique
    }

    /// `sessions,sources` from `velto settings set menu-blocks`. Nil when a name is unknown.
    public static func parse(_ text: String) -> [MenuBlock]? {
        let names = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let blocks = names.compactMap(MenuBlock.init(rawValue:))
        guard !blocks.isEmpty, blocks.count == names.count else { return nil }
        return normalized(blocks)
    }
}

/// A Claude Code session, as `claude agents --json --all` lists it. Read-only: Velto never starts or stops one.
public struct AgentSession: Identifiable, Equatable, Sendable {
    /// Ordered by urgency: what needs you first.
    public enum State: Int, Comparable, CaseIterable, Sendable {
        case waiting, working, done, stuck, idle

        public var label: String {
            switch self {
            case .waiting: "Waiting"
            case .working: "Working"
            case .done: "Done"
            case .stuck: "Stuck"
            case .idle: "Idle"
            }
        }

        public static func < (a: State, b: State) -> Bool { a.rawValue < b.rawValue }
    }

    public var id: String
    public var name: String
    public var cwd: String
    /// Interactive sessions only; background sessions have no terminal.
    public var pid: Int32?
    public var state: State
    /// The name was derived from the folder, not set by the user, so the transcript's title reads better.
    public var nameIsDerived = false

    public init(id: String, name: String, cwd: String, pid: Int32? = nil, state: State, nameIsDerived: Bool = false) {
        self.id = id
        self.name = name
        self.cwd = cwd
        self.pid = pid
        self.state = state
        self.nameIsDerived = nameIsDerived
    }

    public var folder: String { (cwd as NSString).lastPathComponent }
}

/// Reads Claude Code's session list. These are Claude Code's own formats, so anything unexpected is skipped,
/// never fatal.
public enum AgentSessions {
    /// A busy session with neither its state file nor its transcripts changed for this long is shown as stuck,
    /// not working. The state file alone stays still while a subagent runs.
    public static let staleAfter: TimeInterval = 600
    /// Finished background sessions stay listed for a day after they started; waiting or idle ones for a day
    /// after their last activity.
    public static let doneWindow: TimeInterval = 86_400

    /// What `~/.claude/sessions/<pid>.json` adds: when it last changed, and whether the name is derived.
    public struct SessionFile: Equatable, Sendable {
        public var updatedAt: Date?
        public var nameIsDerived: Bool

        public init(updatedAt: Date?, nameIsDerived: Bool) {
            self.updatedAt = updatedAt
            self.nameIsDerived = nameIsDerived
        }
    }

    private struct Entry: Decodable {
        var pid: Int32?
        var cwd: String?
        var kind: String?
        var startedAt: Double?
        var sessionId: String?
        var id: String?
        var name: String?
        var status: String?
        var state: String?
    }

    /// The output of `claude agents --json --all`, most urgent first. `lastActivity` gives a session's latest
    /// transcript time, its subagents' included, so a busy session waiting on a subagent isn't stuck. For background sessions: Claude Code keeps listing abandoned ones as "blocked" for months, even after
    /// their transcript is gone, so one waiting or idle without activity for `doneWindow` is dropped.
    public static func parse(_ data: Data, files: [Int32: SessionFile] = [:], now: Date = Date(),
                             lastActivity: (_ id: String, _ cwd: String) -> Date? = { _, _ in nil }) throws -> [AgentSession] {
        let entries = try JSONDecoder().decode(LossyArray<Entry>.self, from: data).elements
        let sessions = entries.compactMap { entry -> AgentSession? in
            guard let id = entry.sessionId ?? entry.id else { return nil }
            let file = entry.pid.flatMap { files[$0] }
            let started = entry.startedAt.map { Date(timeIntervalSince1970: $0 / 1000) }
            let state: AgentSession.State
            switch (entry.state ?? entry.status ?? "").lowercased() {
            case "blocked", "waiting", "needs_input", "waiting_for_input": state = .waiting
            case "busy", "running", "working":
                let latest = [file?.updatedAt, lastActivity(id, entry.cwd ?? "")].compactMap { $0 }.max()
                let quiet = latest.map { now.timeIntervalSince($0) > staleAfter } ?? false
                state = quiet ? .stuck : .working
            case "done", "completed", "finished":
                if let started, now.timeIntervalSince(started) > doneWindow { return nil }
                state = .done
            default: state = .idle
            }
            let cwd = entry.cwd ?? ""
            if entry.pid == nil, state == .waiting || state == .idle,
               let last = lastActivity(id, cwd) ?? started, now.timeIntervalSince(last) > doneWindow { return nil }
            let name = entry.name?.nonEmpty ?? ((cwd as NSString).lastPathComponent)
            return AgentSession(id: id, name: name.isEmpty ? "Session" : name, cwd: cwd, pid: entry.pid, state: state,
                                nameIsDerived: file?.nameIsDerived ?? false)
        }
        return sessions.sorted { ($0.state, $0.name.lowercased()) < ($1.state, $1.name.lowercased()) }
    }

    /// One `~/.claude/sessions/<pid>.json`. `statusUpdatedAt` only moves on a state change, so the later of it
    /// and `updatedAt` is used.
    public static func sessionFile(_ data: Data) -> (pid: Int32, file: SessionFile)? {
        struct Raw: Decodable { var pid: Int32; var updatedAt: Double?; var statusUpdatedAt: Double?; var nameSource: String? }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }
        let latest = [raw.updatedAt, raw.statusUpdatedAt].compactMap { $0 }.max()
        return (raw.pid, SessionFile(updatedAt: latest.map { Date(timeIntervalSince1970: $0 / 1000) },
                                     nameIsDerived: raw.nameSource == "derived"))
    }

    /// The last `ai-title` in the end of a transcript.
    public static func title(transcriptTail: String) -> String? {
        struct Line: Decodable { var type: String; var aiTitle: String? }
        for line in transcriptTail.split(separator: "\n").reversed() where line.contains("\"ai-title\"") {
            if let parsed = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)), parsed.type == "ai-title",
               let title = parsed.aiTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
        }
        return nil
    }

    /// Claude Code names a project folder after its path with `/` and `.` replaced by `-`.
    public static func transcriptURL(home: URL, cwd: String, sessionID: String) -> URL {
        let slug = cwd.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-")
        return home.appendingPathComponent(".claude/projects/\(slug)/\(sessionID).jsonl")
    }

    /// Runs `claude agents` in the login shell and adds what the session files and transcripts know.
    public static func load(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date()) async throws -> [AgentSession] {
        // Claude Code's own installer puts it in ~/.local/bin, which often only an interactive shell adds to PATH;
        // a login shell can find an older copy (Homebrew) that lacks `agents --json`.
        let native = ["\(home.path)/.local/bin/claude", "\(home.path)/.claude/local/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        let claude = native.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" } ?? "claude"
        let output: String
        do { output = try await Shell.run([claude, "agents", "--json", "--all"], loginShell: true, timeout: 10) }
        catch FetchError.unavailable(let message) where message.contains("unknown option") {
            throw FetchError.unavailable("This Claude Code is too old for claude agents --json. Update it.")
        }
        let folder = home.appendingPathComponent(".claude/sessions")
        var files: [Int32: SessionFile] = [:]
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url), let (pid, file) = sessionFile(data) { files[pid] = file }
        }
        var sessions: [AgentSession]
        let activity = { (id: String, cwd: String) -> Date? in
            let transcript = transcriptURL(home: home, cwd: cwd, sessionID: id)
            let subagents = transcript.deletingPathExtension().appendingPathComponent("subagents")
            let children = (try? FileManager.default.contentsOfDirectory(
                at: subagents, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            return ([transcript] + children.filter { $0.pathExtension == "jsonl" })
                .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
                .max()
        }
        do { sessions = try parse(Data(output.utf8), files: files, now: now, lastActivity: activity) }
        catch { throw FetchError.unavailable("Unexpected output from claude agents") }
        for index in sessions.indices where sessions[index].nameIsDerived {
            let url = transcriptURL(home: home, cwd: sessions[index].cwd, sessionID: sessions[index].id)
            if let tail = tail(of: url), let title = title(transcriptTail: tail) { sessions[index].name = title }
        }
        return sessions
    }

    /// The last 64 KB: transcripts grow to many megabytes, and the title is rewritten near the end.
    static func tail(of url: URL, bytes: UInt64 = 65_536) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        try? handle.seek(toOffset: end > bytes ? end - bytes : 0)
        return (try? handle.readToEnd()).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// The few process facts the sessions list needs, read with sysctl instead of spawning `ps`.
public enum ProcessTree {
    private static func info(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }

    public static func parent(of pid: Int32) -> Int32? {
        info(pid).map(\.kp_eproc.e_ppid).flatMap { $0 > 1 ? $0 : nil }
    }

    /// "/dev/ttys016", or nil for a process without a terminal.
    public static func tty(of pid: Int32) -> String? {
        guard let device = info(pid)?.kp_eproc.e_tdev, device != -1, let name = devname(device, S_IFCHR) else { return nil }
        return "/dev/" + String(cString: name)
    }
}
