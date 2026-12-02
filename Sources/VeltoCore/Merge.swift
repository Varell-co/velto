import Foundation

/// What one check changed for one source.
public struct MergeResult: Sendable {
    public var source: SourceSnapshot
    /// Alerts absent from the previous good check. Empty without a baseline, so a first check or a
    /// source coming back never floods notifications.
    public var started: [Alert]
    /// Alerts that stopped firing in this check, under the same baseline rule.
    public var ended: [Alert]
    public var escalated: [Alert]
    public var startedChecks: [Check] = []
    public var endedChecks: [Check] = []
}

/// Folds one check result into a source's previous state. Pure, so the checks can pin it down; the app
/// calls it from `Monitor.apply`.
public enum SnapshotMerge {
    public static let resolvedWindow: TimeInterval = 3600
    public static let resolvedLimit = 20
    /// Alerts kept per source. Parsers sort worst first, so a flood keeps what matters most.
    public static let alertLimit = 1000
    /// Characters kept of each annotation and summary: a runbook link fits, a pasted log does not.
    public static let textLimit = 2000

    public static func merge(previous: SourceSnapshot, result: Result<[Alert], Error>, now: Date) -> MergeResult {
        merge(previous: previous, result: result.map { SourceResult(alerts: $0) }, now: now)
    }

    public static func merge(previous: SourceSnapshot, result: Result<SourceResult, Error>, now: Date) -> MergeResult {
        var next = previous
        next.lastAttempt = now
        next.resolved = prune(previous.resolved, now: now)
        guard case .success(let checked) = result else {
            // A failed check changes nothing but the error: cached alerts and checks stay, marked as such.
            if case .failure(let error) = result {
                next.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                next.retryUntil = (error as? FetchError)?.retryUntil
            }
            return MergeResult(source: next, started: [], ended: [], escalated: [])
        }
        let candidates = checked.retainPreviousAlerts ? checked.alerts + previous.alerts : checked.alerts
        var ids = Set<String>()
        var fresh: [Alert] = []
        for alert in candidates where ids.insert(alert.id).inserted {
            fresh.append(trimmed(alert))
            if fresh.count == alertLimit { break }
        }
        next.checks = checked.checks
        next.count = checked.count
        next.retryUntil = checked.retryUntil
        let hasBaseline = previous.lastSuccess != nil
        let known = Dictionary(previous.alerts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let previouslySuppressed = Dictionary(previous.suppressedAlerts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        next.suppressedAlerts = checked.suppressedAlerts.prefix(alertLimit).map { alert in
            var alert = trimmed(alert)
            if let before = known[alert.id] { alert.firstSeen = before.firstSeen ?? previous.lastSuccess ?? now }
            else { alert.firstSeen = previouslySuppressed[alert.id]?.firstSeen }
            return alert
        }
        let suppressed = Set(next.suppressedAlerts.map(\.id))
        var started: [Alert] = []
        var escalated: [Alert] = []
        next.alerts = fresh.map { alert in
            var alert = alert
            if let before = known[alert.id] {
                alert.firstSeen = before.firstSeen
                if alert.severity < before.severity { escalated.append(alert) }
            } else if let before = previouslySuppressed[alert.id] {
                alert.firstSeen = before.firstSeen ?? alert.activeAt ?? now
            } else if hasBaseline {
                alert.firstSeen = now
                started.append(alert)
            } else {
                // A first check without an upstream start time cannot establish when the alert began.
                alert.firstSeen = alert.activeAt
            }
            return alert
        }
        let firing = ids
        let tracked = previous.alerts + previous.suppressedAlerts.filter { $0.firstSeen != nil }
        let ended = hasBaseline && !checked.retainPreviousAlerts
            ? tracked.filter { !firing.contains($0.id) && !suppressed.contains($0.id) } : []
        let endedIDs = Set(ended.map(\.id))
        let carried = next.resolved.filter { !firing.contains($0.id) && !endedIDs.contains($0.id) && !suppressed.contains($0.id) }
        next.resolved = Array((ended.map { ResolvedAlert(alert: $0, resolvedAt: now) } + carried).prefix(resolvedLimit))
        next.error = nil
        next.lastSuccess = now
        let priorChecks = Dictionary(previous.checks.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        let newChecks = Dictionary(checked.checks.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        let startedChecks = hasBaseline && !previous.isOffline && !previous.isPaused ? checked.checks.filter { check in
            guard let before = priorChecks[check.id], before != .unknown, check.state.isBreach else { return false }
            return check.state.severity < before.severity
        } : []
        let endedChecks = previous.checks.filter { $0.state.isBreach && newChecks[$0.id]?.isBreach != true }
        return MergeResult(source: next, started: started, ended: ended, escalated: escalated,
                           startedChecks: startedChecks, endedChecks: endedChecks)
    }

    static func trimmed(_ alert: Alert) -> Alert {
        var alert = alert
        func cap(_ text: String) -> String { text.count > textLimit ? String(text.prefix(textLimit)) + "…" : text }
        alert.summary = alert.summary.map(cap)
        alert.annotations = alert.annotations.mapValues(cap)
        return alert
    }

    static func prune(_ resolved: [ResolvedAlert], now: Date) -> [ResolvedAlert] {
        Array(resolved.filter { now.timeIntervalSince($0.resolvedAt) < resolvedWindow }.prefix(resolvedLimit))
    }
}
