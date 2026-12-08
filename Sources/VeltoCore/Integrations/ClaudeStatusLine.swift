import Foundation

/// `velto statusline`: Claude Code pipes its status line JSON to it on every update. Velto saves the
/// plan limits in it, then hands the same JSON to the user's previous status line command, so that
/// command keeps working. Lives in VeltoCore so it can be tested; the CLI only calls `run`.
public enum ClaudeStatusLine {
    /// Window keys Claude Code documents, with their lengths. Others are labeled by key.
    static let knownWindows = ["five_hour": 300, "seven_day": 10080]

    /// The windows under `rate_limits` that carry `used_percentage`. Nil when there are none: Claude Code
    /// sends them only for Pro, Max and Ultra, and only after a session's first response.
    public static func parse(stdin: Data, now: Date = Date()) -> PlanUsage? {
        guard let json = try? JSONSerialization.jsonObject(with: stdin) as? [String: Any],
              let limits = json["rate_limits"] as? [String: Any] else { return nil }
        let windows = limits.compactMap { key, value -> PlanWindow? in
            guard let window = value as? [String: Any], let used = (window["used_percentage"] as? NSNumber)?.doubleValue else { return nil }
            return PlanWindow(id: key, minutes: knownWindows[key], usedPercent: used, resetsAt: date(window["resets_at"]))
        }
        .sorted(by: windowOrder)
        return windows.isEmpty ? nil : PlanUsage(windows: windows, observedAt: now)
    }

    /// Unix seconds, or an ISO 8601 string just in case.
    private static func date(_ value: Any?) -> Date? {
        if let seconds = (value as? NSNumber)?.doubleValue { return Date(timeIntervalSince1970: seconds) }
        return (value as? String).flatMap(CodexLog.date)
    }

    /// What Velto prints when there is no command to wrap, or it failed: "Claude 5h 68% · wk 21%".
    public static func fallbackLine(_ usage: PlanUsage?, now: Date = Date()) -> String {
        let windows = openWindows(usage, now: now)
        guard !windows.isEmpty else { return "Claude" }
        return "Claude " + windows.map { "\($0.shortLabel) \(PinnedQuery.Unit.whole($0.usedPercent))%" }.joined(separator: " · ")
    }

    private static func openWindows(_ usage: PlanUsage?, now: Date) -> [PlanWindow] {
        (usage?.windows ?? []).filter { ($0.resetsAt ?? .distantFuture) > now }.sorted(by: windowOrder)
    }

    private static func windowOrder(_ lhs: PlanWindow, _ rhs: PlanWindow) -> Bool {
        (lhs.minutes ?? .max, lhs.id) < (rhs.minutes ?? .max, rhs.id)
    }

    /// Saves the limits (when they changed), runs `then` with the same stdin, and returns what to print.
    /// The wrapped command gets `timeout` seconds; when it fails, times out or prints nothing, Velto's own
    /// line stands in, so the status line never goes blank.
    public static func run(stdin: Data, then command: String?, usageURL: URL, timeout: TimeInterval = 2,
                           now: Date = Date()) async -> String {
        let usage = currentUsage(stdin: stdin, usageURL: usageURL, now: now)
        if let command, !command.trimmingCharacters(in: .whitespaces).isEmpty,
           let output = try? await Shell.execute(["/bin/sh", "-c", command], loginShell: false, timeout: timeout, input: stdin),
           !output.timedOut, output.status == 0, !output.stdout.isEmpty {
            return output.stdout
        }
        return fallbackLine(usage, now: now)
    }

    private static func currentUsage(stdin: Data, usageURL: URL, now: Date) -> PlanUsage? {
        let incoming = openWindows(parse(stdin: stdin, now: now), now: now)
        guard !incoming.isEmpty else { return ClaudePlan.load(usageURL) }
        let lock = InstanceLock.acquire(at: usageURL.appendingPathExtension("lock"), waiting: true)
        return withExtendedLifetime(lock) {
            let saved = ClaudePlan.load(usageURL)
            var windows = Dictionary(openWindows(saved, now: now).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var acceptedChange = false
            var rejectedLower = false
            for window in incoming {
                if let old = windows[window.id], old.resetsAt == window.resetsAt, old.usedPercent > window.usedPercent {
                    rejectedLower = true
                    continue
                }
                if windows[window.id] != window { acceptedChange = true }
                windows[window.id] = window
            }
            let merged = PlanUsage(windows: windows.values.sorted(by: windowOrder),
                                   observedAt: acceptedChange || !rejectedLower ? now : saved?.observedAt ?? now)
            // Same readings still refresh once a minute. A lower reading for the same window cannot refresh them.
            let changed = saved?.windows != merged.windows
            let refreshed = merged.observedAt.timeIntervalSince(saved?.observedAt ?? .distantPast) > 60
            if lock != nil, changed || refreshed {
                try? Store.writeData(Store.encoder.encode(merged), to: usageURL)
            }
            return merged
        }
    }

    /// `'it'\''s'`: safe to paste into `sh -c`.
    public static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The first word of a command, unquoted, and the rest. Understands the quoting `shellQuote` writes
    /// and plain unquoted words; that is all Velto needs to read back what it wrote.
    static func splitFirstWord(_ command: String) -> (String, Substring)? {
        var rest = Substring(command.trimmingCharacters(in: .whitespaces))
        var word = ""
        while let ch = rest.first, ch != " " {
            if ch == "'" {
                rest = rest.dropFirst()
                guard let end = rest.firstIndex(of: "'") else { return nil }
                word += rest[..<end]
                rest = rest[rest.index(after: end)...]
            } else if ch == "\\", rest.count > 1 {
                word.append(rest[rest.index(after: rest.startIndex)])
                rest = rest.dropFirst(2)
            } else {
                word.append(ch)
                rest = rest.dropFirst()
            }
        }
        return word.isEmpty ? nil : (word, rest.drop { $0 == " " })
    }
}

/// Edits `statusLine` in `~/.claude/settings.json`, and nothing else, on an explicit click. The rules are
/// pure functions on the decoded JSON; the file functions around them do the reading and writing.
public enum ClaudeSettings {
    public enum State: Equatable {
        /// `command` is the status line command set now, if any.
        case notConnected(command: String?)
        /// `wrapped` is the command Velto runs after itself.
        case connected(wrapped: String?)
        /// Velto's command points at another copy of Velto (it moved, or a dev build).
        case stalePath
        /// Velto's line was replaced by hand after it connected.
        case changedByHand
    }

    public enum Failure: LocalizedError, Equatable {
        case invalidJSON
        case changedByHand
        case translocated

        public var errorDescription: String? {
            switch self {
            case .invalidJSON: "settings.json isn't valid JSON · Velto won't change it"
            case .changedByHand: "The status line was changed since Velto set it · edit settings.json by hand"
            case .translocated: "Move Velto to Applications first"
            }
        }
    }

    /// A quarantined app opened where its ZIP was extracted runs from a random read-only mount that is gone
    /// once it quits (App Translocation). A path inside it must not be written into settings or a plugin.
    public static func isTranslocated(_ path: String) -> Bool { path.contains("/AppTranslocation/") }

    /// What Velto wrote, and what `statusLine` was before (nil when there was none).
    public struct Record {
        public var original: Any?
        public var written: [String: Any]

        public init(original: Any?, written: [String: Any]) { self.original = original; self.written = written }
    }

    public static var settingsURL: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json") }

    /// The Velto executable and the wrapped command in a status line command Velto wrote, or nil when the
    /// command isn't Velto's.
    static func parseVelto(_ command: String?) -> (path: String, wrapped: String?)? {
        guard let command, let (path, rest) = ClaudeStatusLine.splitFirstWord(command),
              (path as NSString).lastPathComponent == "velto",
              let (sub, args) = ClaudeStatusLine.splitFirstWord(String(rest)), sub == "statusline" else { return nil }
        guard let (flag, value) = ClaudeStatusLine.splitFirstWord(String(args)), flag == "--then" else { return (path, nil) }
        return (path, ClaudeStatusLine.splitFirstWord(String(value)).map { $0.0 })
    }

    /// `velto statusline` always exits 0, so the `||` branch runs only when Velto can't start (the app
    /// moved or was deleted). Then the wrapped command still gets Claude Code's JSON, untouched on stdin.
    /// `sh -c` keeps a wrapped `a; b` from running `b` after Velto too.
    static func command(veltoPath: String, wrapped: String?) -> String {
        let velto = ClaudeStatusLine.shellQuote(veltoPath) + " statusline"
        guard let wrapped else { return velto }
        let quoted = ClaudeStatusLine.shellQuote(wrapped)
        return velto + " --then " + quoted + " || sh -c " + quoted
    }

    private static func command(_ statusLine: Any?) -> String? { (statusLine as? [String: Any])?["command"] as? String }

    static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (a?, b?): (a as AnyObject).isEqual(b)
        default: false
        }
    }

    public static func state(settings: [String: Any], record: Record?, veltoPath: String) -> State {
        let current = settings["statusLine"]
        if let velto = parseVelto(command(current)) {
            return velto.path == veltoPath ? .connected(wrapped: velto.wrapped) : .stalePath
        }
        if let record, !same(current, record.written), !same(current, record.original) { return .changedByHand }
        return .notConnected(command: command(current))
    }

    /// Sets `statusLine` to run Velto, then the command that was there. Other keys of the object
    /// (`padding`, `refreshInterval`) stay. Connecting again (Reconnect) keeps the first original.
    public static func connect(settings: [String: Any], record: Record?, veltoPath: String) -> ([String: Any], Record) {
        let current = settings["statusLine"]
        let original: Any?
        let wrapped: String?
        if let velto = parseVelto(command(current)) {
            wrapped = velto.wrapped
            original = record?.original ?? wrapped.map { ["type": "command", "command": $0] }
        } else {
            original = current
            let object = current as? [String: Any]
            wrapped = (object?["type"] as? String ?? "command") == "command" ? command(current) : nil
        }
        var line = current as? [String: Any] ?? [:]
        line["type"] = "command"
        line["command"] = command(veltoPath: veltoPath, wrapped: wrapped)
        var settings = settings
        settings["statusLine"] = line
        return (settings, Record(original: original, written: line))
    }

    /// Puts the original `statusLine` back exactly, or removes the key when there was none. Refuses when
    /// the value is no longer what Velto wrote.
    public static func disconnect(settings: [String: Any], record: Record) throws -> [String: Any] {
        guard same(settings["statusLine"], record.written) else { throw Failure.changedByHand }
        var settings = settings
        settings["statusLine"] = record.original
        return settings
    }

    // MARK: Files

    /// Reconnects when the status line runs a copy of Velto that no longer exists, so moving the app
    /// doesn't leave Claude Code on the fallback. A copy that still exists (a dev build) keeps the line.
    @discardableResult
    public static func repairMoved(veltoPath: String, settingsURL: URL = settingsURL, recordURL: URL = Store.claudeStatusLineURL,
                                   backupURL: URL = Store.claudeSettingsBackupURL) throws -> Bool {
        guard !isTranslocated(veltoPath), let velto = parseVelto(command(try load(settingsURL)["statusLine"])), velto.path != veltoPath,
              !FileManager.default.isExecutableFile(atPath: velto.path) else { return false }
        try connect(veltoPath: veltoPath, settingsURL: settingsURL, recordURL: recordURL, backupURL: backupURL)
        return true
    }

    /// A missing file is empty settings; an unreadable one is an error, so Velto never overwrites it.
    public static func load(_ url: URL = settingsURL) throws -> [String: Any] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidJSON }
        return object
    }

    public static func loadRecord(_ url: URL = Store.claudeStatusLineURL) -> Record? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let written = object["written"] as? [String: Any] else { return nil }
        let original = object["original"]
        return Record(original: original is NSNull ? nil : original, written: written)
    }

    public static func connect(veltoPath: String, settingsURL: URL = settingsURL, recordURL: URL = Store.claudeStatusLineURL,
                               backupURL: URL = Store.claudeSettingsBackupURL) throws {
        guard !isTranslocated(veltoPath) else { throw Failure.translocated }
        let settings = try load(settingsURL)
        // The whole file, once: a way back if anything else in it ever looks wrong.
        if !FileManager.default.fileExists(atPath: backupURL.path), let data = try? Data(contentsOf: settingsURL) {
            try Store.writeData(data, to: backupURL)
        }
        let (updated, record) = connect(settings: settings, record: loadRecord(recordURL), veltoPath: veltoPath)
        try write(updated, to: settingsURL)
        try save(record, to: recordURL)
    }

    public static func disconnect(settingsURL: URL = settingsURL, recordURL: URL = Store.claudeStatusLineURL) throws {
        guard let record = loadRecord(recordURL) else { throw Failure.changedByHand }
        try write(try disconnect(settings: try load(settingsURL), record: record), to: settingsURL)
        try? FileManager.default.removeItem(at: recordURL)
    }

    private static func write(_ settings: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys])
        // Through a symlink, as dotfile setups have it: an atomic write would replace the link with a file.
        let target = url.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Atomic, but not with Data.write: its new file takes default permissions, and settings.json can
        // hold API keys in `env`. The new file gets the original's permissions (0600 when there is none)
        // before any byte is written.
        let original = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.posixPermissions] as? NSNumber
        try replace(target, with: data + Data("\n".utf8), permissions: mode_t(original?.uint16Value ?? 0o600))
    }

    /// Writes `data` to a temporary file beside `url` with `permissions`, then renames it over `url`.
    static func replace(_ url: URL, with data: Data, permissions: mode_t) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        func failure() -> Error { NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path]) }
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw failure() }
        var ok = fchmod(fd, permissions & 0o7777) == 0
        if ok {
            ok = data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if written <= 0 { return false }
                    offset += written
                }
                return true
            } && fsync(fd) == 0
        }
        let error = ok ? nil : failure()
        close(fd)
        if let error { unlink(temp.path); throw error }
        guard rename(temp.path, url.path) == 0 else { let error = failure(); unlink(temp.path); throw error }
    }

    private static func save(_ record: Record, to url: URL) throws {
        let object: [String: Any] = ["original": record.original ?? NSNull(), "written": record.written]
        try Store.writeData(JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), to: url)
    }
}
