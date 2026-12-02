import Foundation

/// One Alertmanager-style label condition: `instance="db-02"`, `env!="dev"`, `namespace=~"staging.*"`.
/// Used by local snoozes and upstream silences alike, so both mean the same thing.
public struct LabelMatcher: Codable, Hashable, Sendable, Identifiable {
    private static let regexes: NSCache<NSString, NSRegularExpression> = {
        let cache = NSCache<NSString, NSRegularExpression>()
        cache.countLimit = 256
        return cache
    }()
    private static let regexLock = NSLock()

    public enum Op: String, Codable, CaseIterable, Sendable {
        case equal = "=", notEqual = "!=", regex = "=~", notRegex = "!~"

        public var isRegex: Bool { self == .regex || self == .notRegex }
        public var isEqual: Bool { self == .equal || self == .regex }
    }

    public var id = UUID()
    public var name: String
    public var op: Op
    public var value: String

    public init(_ name: String, _ op: Op = .equal, _ value: String) {
        self.name = name; self.op = op; self.value = value
    }

    enum CodingKeys: String, CodingKey { case name, op, value }

    /// Like Alertmanager: a missing label is an empty value, and regexes match the whole value.
    public func matches(_ alert: Alert) -> Bool {
        let actual = Self.value(of: name, in: alert)
        let hit: Bool
        if op.isRegex {
            guard let regex = Self.regex(value) else { return false }
            hit = regex.firstMatch(in: actual, range: NSRange(actual.startIndex..., in: actual)) != nil
        } else {
            hit = actual == value
        }
        return op.isEqual ? hit : !hit
    }

    /// Nil when the pattern doesn't compile, for the editor to say so.
    public static func regex(_ pattern: String) -> NSRegularExpression? {
        regexLock.lock()
        defer { regexLock.unlock() }
        let key = pattern as NSString
        if let regex = regexes.object(forKey: key) { return regex }
        guard let regex = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$") else { return nil }
        regexes.setObject(regex, forKey: key)
        return regex
    }

    public var isValid: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty && (!op.isRegex || Self.regex(value) != nil) }

    /// `alertname` falls back to the alert's name: sources without labels (status pages, Docker) still match.
    private static let localAlertID = "__velto_alert_id"

    static func value(of label: String, in alert: Alert) -> String {
        if label == localAlertID { return alert.id }
        if let value = alert.labels[label] { return value }
        return label == "alertname" ? alert.name : ""
    }

    var isLocalOnly: Bool { name == Self.localAlertID }

    /// `instance="db-02"`.
    public var text: String { "\(name)\(op.rawValue)\"\(value)\"" }

    /// The local matchers that pick exactly this alert: its labels, or its ID when it has no labels.
    public static func exact(_ alert: Alert, upstream: Bool = false) -> [LabelMatcher] {
        guard !alert.labels.isEmpty else {
            return [upstream ? LabelMatcher("alertname", .equal, alert.name) : LabelMatcher(localAlertID, .equal, alert.id)]
        }
        var labels = alert.labels
        if labels["alertname"] == nil { labels["alertname"] = alert.name }
        // alertname first, then the rest alphabetically: the order people read them in.
        return labels.sorted { ($0.key == "alertname" ? 0 : 1, $0.key) < ($1.key == "alertname" ? 0 : 1, $1.key) }
            .map { LabelMatcher($0.key, .equal, $0.value) }
    }
}

extension Array where Element == LabelMatcher {
    /// All must hold. An empty list matches nothing: a snooze must never swallow a whole source by accident.
    public func matches(_ alert: Alert) -> Bool { !isEmpty && allSatisfy { $0.matches(alert) } }

    public var text: String { map(\.text).joined(separator: ", ") }
}

extension Snooze {
    /// The editor's durations. "Until resolved" is separate: only a local snooze can wait for that.
    public static func durations(now: Date = Date(), calendar: Calendar = .current) -> [(label: String, until: Date)] {
        let nine = presets(now: now, calendar: calendar)[2].until
        let minutes: [(String, Double)] = [("15 Minutes", 15), ("30 Minutes", 30), ("1 Hour", 60), ("2 Hours", 120), ("4 Hours", 240),
                                           ("8 Hours", 480), ("1 Day", 1440), ("3 Days", 4320), ("1 Week", 10080)]
        return minutes.map { ($0.0, now.addingTimeInterval($0.1 * 60)) } + [("Until Tomorrow 09:00", nine)]
    }

    /// Drops "until resolved" snoozes of a source that no longer match any of its alerts. Only call it
    /// after a successful check: a cached list from an unreachable source proves nothing.
    public static func endResolved(_ mutes: inout [Mute], source: SourceSnapshot) {
        let alerts = source.alerts + source.suppressedAlerts
        mutes.removeAll { mute in
            mute.untilResolved && mute.sourceID == source.id && !alerts.contains { mute.matches($0, in: source.id) }
        }
    }
}

extension SilenceRequest {
    /// POST `{base}/api/v2/silences` for any matchers, with the user's comment.
    public static func make(source: Source, matchers: [LabelMatcher], until: Date, comment: String = SilenceRequest.comment,
                            now: Date = Date(), user: String, credentials: Credentials = Credentials()) -> URLRequest? {
        guard let base = source.alertmanagerBase, let url = URL(string: base + "/api/v2/silences"), !matchers.isEmpty, !matchers.contains(where: \.isLocalOnly) else { return nil }
        struct Matcher: Encodable { let name: String; let value: String; let isEqual: Bool; let isRegex: Bool }
        struct Body: Encodable { let matchers: [Matcher]; let startsAt: String; let endsAt: String; let createdBy: String; let comment: String }
        let formatter = ISO8601DateFormatter()
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = Body(matchers: matchers.map { Matcher(name: $0.name, value: $0.value, isEqual: $0.op.isEqual, isRegex: $0.op.isRegex) },
                        startsAt: formatter.string(from: now), endsAt: formatter.string(from: until),
                        createdBy: user, comment: trimmed.isEmpty ? SilenceRequest.comment : trimmed)
        var request = source.request(for: url, credentials: credentials)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        request.httpBody = try? encoder.encode(body)
        return request
    }
}
