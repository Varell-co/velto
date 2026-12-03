import SwiftUI
import VeltoCore

/// Rebuild lists and counts when a deadline changes their meaning. Relative-time text can tick on its own.
struct SnapshotTimeline<Content: View>: View {
    let snapshot: Snapshot
    var pauseUntil: Date?
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        let now = Date()
        var dates = Set<Date>()
        if let pauseUntil { dates.insert(pauseUntil) }
        if let checked = snapshot.checkedAt {
            dates.insert(checked)
            dates.insert(checked.addingTimeInterval(snapshot.staleAfter + 0.001))
        }
        for source in snapshot.sources {
            for alert in source.alerts {
                if let until = alert.snoozedUntil, until < Mute.resolvedEnd { dates.insert(until) }
                if let seen = alert.firstSeen { dates.insert(seen.addingTimeInterval(Alert.newWindow)) }
            }
            for item in source.resolved { dates.insert(item.resolvedAt.addingTimeInterval(SnapshotMerge.resolvedWindow)) }
        }
        return TimelineView(.explicit([now] + dates.filter { $0 > now }.sorted())) { context in
            content(max(context.date, now))
        }
    }
}

/// Relative times ("12s ago", "resets in 3 m"). Every 5 s, not every second: a changed label re-lays out
/// the whole window, which was most of Velto's CPU while it was open. `Format.ago` counts in 5 s steps to match.
struct LiveTime<Content: View>: View {
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in content(context.date) }
    }
}
