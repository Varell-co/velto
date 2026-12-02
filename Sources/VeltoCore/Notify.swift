import Foundation

/// Per source: which alerts may notify.
public enum NotifyLevel: String, Codable, CaseIterable, Sendable {
    case all, critical, off

    public var label: String {
        switch self {
        case .all: "All alerts"
        case .critical: "Critical only"
        case .off: "Off"
        }
    }
}

/// When a notification plays a sound.
public enum NotifySound: String, Codable, CaseIterable, Sendable {
    case critical, all, never

    public var label: String {
        switch self {
        case .critical: "Critical alerts"
        case .all: "Every notification"
        case .never: "Never"
        }
    }

    public func plays(for severity: Severity) -> Bool {
        switch self {
        case .all: true
        case .never: false
        case .critical: severity == .critical
        }
    }

    public func plays(for notice: Notice) -> Bool { plays(for: notice.severity) }
}

/// Notifications that aren't about one firing alert, and the severity their sound follows.
public enum Notice: Sendable {
    /// "N critical alerts still firing".
    case reminders
    /// "is unreachable".
    case unreachable
    /// "Resolved: …" and "N alerts resolved".
    case resolved
    /// "is back".
    case recovered

    public var severity: Severity {
        switch self {
        case .reminders: .critical
        case .unreachable: .warning
        case .resolved, .recovered: .info
        }
    }
}

extension Config {
    public func notificationsPaused(now: Date = Date()) -> Bool { (notificationsPausedUntil ?? .distantPast) > now }

    /// Every rule that can keep an alert from notifying, in one place: the one-off pause, the source's
    /// level, the minimum severity, snoozes and quiet hours. An alert without a severity is never held
    /// back by a severity rule: unknown is worth a look.
    public func shouldNotify(_ alert: Alert, sourceID: UUID, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        if notificationsPaused(now: now) { return false }
        let level = sources.first { $0.id == sourceID }?.notify ?? .all
        if level == .off { return false }
        let labeled = alert.severity != .none
        if level == .critical, labeled, alert.severity != .critical { return false }
        if labeled, notifyMinimum != .none, alert.severity == .paused || alert.severity > notifyMinimum { return false }
        if mutes.contains(where: { $0.until > now && $0.matches(alert, in: sourceID) }) { return false }
        return quietHours?.allows(alert, at: now, calendar: calendar) ?? true
    }

    /// Source notices (unreachable, back online) follow the pause, the source's level and quiet hours.
    public func shouldNotifySource(_ sourceID: UUID, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard notifyOffline, !notificationsPaused(now: now) else { return false }
        if sources.first(where: { $0.id == sourceID })?.notify == .off { return false }
        return !(quietHours?.contains(now, calendar: calendar) ?? false)
    }
}

/// Re-notifies for critical alerts that keep firing, so a page sent at 3 a.m. isn't forgotten by 9.
public enum Reminders {
    static func key(_ source: UUID, _ alert: String) -> String { "\(source.uuidString)/\(alert)" }

    /// Seeds new critical alerts and retains the clock while their source is paused or offline.
    /// The caller records a new time only after the reminder passes its notification rules.
    public static func due(_ sources: [SourceSnapshot], last: inout [String: Date], interval: TimeInterval,
                           now: Date) -> [(source: SourceSnapshot, alert: Alert)] {
        var due: [(source: SourceSnapshot, alert: Alert)] = []
        var seen = Set<String>()
        for source in sources {
            for alert in source.alerts where alert.severity == .critical {
                let key = key(source.id, alert.id)
                seen.insert(key)
                let since = last[key] ?? now
                last[key] = since
                if !source.isPaused, !source.isOffline, !alert.isSnoozed(now: now),
                   now.timeIntervalSince(since) >= interval {
                    due.append((source, alert))
                }
            }
        }
        last = last.filter { seen.contains($0.key) }
        return due
    }

    /// The reminder map at launch. Alerts with a saved time keep it, so a restart doesn't reset the
    /// clock; alerts without one count as just notified and wait a full interval. Saved keys for alerts
    /// no longer in the snapshot are dropped.
    public static func seed(_ sources: [SourceSnapshot], now: Date, keeping saved: [String: Date] = [:]) -> [String: Date] {
        var last: [String: Date] = [:]
        for source in sources {
            for alert in source.alerts {
                let key = key(source.id, alert.id)
                last[key] = saved[key] ?? now
            }
        }
        return last
    }
}

public struct NotificationAlert: Equatable, Sendable {
    public let sourceID: UUID
    public let alertID: String
    public let name: String

    public init(sourceID: UUID, alertID: String, name: String) {
        self.sourceID = sourceID
        self.alertID = alertID
        self.name = name
    }

    public var payload: [String: String] { ["source": sourceID.uuidString, "alert": alertID, "name": name] }

    public init?(payload: [String: String]) {
        guard let source = payload["source"].flatMap(UUID.init(uuidString:)),
              let alert = payload["alert"], let name = payload["name"] else { return nil }
        self.init(sourceID: source, alertID: alert, name: name)
    }
}

/// App bookkeeping that must survive a restart, in `state.json`. Kept out of `snapshot.json`, which is
/// the CLI's read contract.
public struct AppState: Codable, Equatable, Sendable {
    public var version = 1
    /// When each critical alert last notified, by `Reminders` key.
    public var lastReminded: [String: Date] = [:]

    public init(lastReminded: [String: Date] = [:]) { self.lastReminded = lastReminded }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        lastReminded = try c.decodeIfPresent([String: Date].self, forKey: .lastReminded) ?? [:]
    }
}

/// Turns failed checks into "unreachable" and "back online" notices. One failed check is a blip: a
/// source counts as down after `threshold` failures in a row, and only a source that was reported
/// down is reported back.
public struct OutageTracker: Sendable {
    public static let threshold = 2
    private struct Failure: Sendable {
        var first: Date
        var count = 0
    }

    private var failures: [UUID: Failure] = [:]
    private var reported: Set<UUID> = []

    public init() {}

    /// Call with the sources checked in this round, after merging.
    public mutating func update(_ checked: [SourceSnapshot], now: Date,
                                minimumSpan: (UUID) -> TimeInterval = { _ in 30 },
                                canReport: (UUID) -> Bool = { _ in true }) -> (down: [SourceSnapshot], up: [SourceSnapshot]) {
        var down: [SourceSnapshot] = [], up: [SourceSnapshot] = []
        for source in checked {
            if source.isOffline {
                let failure = failures[source.id, default: Failure(first: now)]
                failures[source.id] = Failure(first: failure.first, count: failure.count + 1)
                if failure.count + 1 >= Self.threshold, now.timeIntervalSince(failure.first) >= minimumSpan(source.id),
                   canReport(source.id), reported.insert(source.id).inserted {
                    down.append(source)
                }
            } else {
                failures[source.id] = nil
                if reported.remove(source.id) != nil { up.append(source) }
            }
        }
        return (down, up)
    }

    /// Forgets a source that was removed or switched off, so it isn't reported back later.
    public mutating func forget(_ id: UUID) {
        failures[id] = nil
        reported.remove(id)
    }
}

/// Export and import of sources as JSON. Secrets stay in the Keychain; an imported source that needs
/// one asks for it in its editor.
public enum Backup {
    public struct File: Codable, Sendable {
        public var version = 1
        public var sources: [Source]
    }

    public static func export(_ sources: [Source]) throws -> Data {
        try Store.encoder.encode(File(sources: sources))
    }

    /// A source that would run a command on this Mac or trust any certificate: it is imported switched
    /// off, so nothing runs until the user has looked at it in its editor.
    public static func needsReview(_ source: Source) -> Bool {
        (source.auth == .command && !source.tokenCommand.trimmingCharacters(in: .whitespaces).isEmpty) || source.skipTLSVerify
            || (source.kind == .command && !source.command.trimmingCharacters(in: .whitespaces).isEmpty)
            || source.requires?.command?.isEmpty == false
    }

    /// Sources from a backup that aren't configured yet, matched by id or source settings. Accepts a
    /// backup file or a whole config.json. Sources that `needsReview` come back disabled.
    public static func sources(from data: Data, existing: [Source]) throws -> [Source] {
        let decoded: [Source]
        if let file = try? Store.decoder.decode(File.self, from: data) { decoded = file.sources }
        else { decoded = try Store.decoder.decode(Config.self, from: data).sources }
        // Same rules as a source saved from the CLI, so a hand-edited backup can't bring in foreign settings.
        return unconfigured(decoded.map { $0.normalized() }, existing: existing).map { source in
            var source = source
            if needsReview(source) { source.enabled = false }
            return source
        }
    }

    /// Keep distinct entries in one file, except repeated ids and kinds that read the same local data.
    static func unconfigured(_ incoming: [Source], existing: [Source]) -> [Source] {
        var ids = Set(existing.map(\.id))
        var known = Set(existing.map { Identity($0.normalized()) })
        return incoming.filter { source in
            let identity = Identity(source.normalized())
            guard !known.contains(identity), ids.insert(source.id).inserted else { return false }
            if identity.kind == .thisMac || identity.kind.isPlan { known.insert(identity) }
            return true
        }
    }

    private struct Identity: Hashable {
        let kind: SourceKind
        var url = "", orgID = "", datasourceUID = "", username = "", dockerContext = ""
        var command = "", commandName = ""
        var repos: [String] = []
        var probes: [Probe] = []
        var queries: [PinnedQuery] = []
        var watchTargets = false

        init(_ source: Source) {
            kind = source.kind
            guard kind != .thisMac, !kind.isPlan else { return }
            url = source.url
            orgID = source.orgID
            datasourceUID = kind == .grafana && source.datasourceUID.isEmpty ? "grafana" : source.datasourceUID
            username = source.username
            dockerContext = source.dockerContext
            command = source.command
            if kind == .command { commandName = source.name }
            repos = source.repos
            watchTargets = source.watchTargets
            // Equivalent probes and queries can have different ids on different Macs.
            let ignoredID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            probes = source.probes.map {
                var probe = $0
                probe.id = ignoredID
                return probe
            }
            queries = source.queries.map {
                var query = $0
                query.id = ignoredID
                return query
            }
        }
    }
}
