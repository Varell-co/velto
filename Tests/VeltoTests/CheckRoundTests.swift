import Foundation
import Testing
@testable import VeltoCore

@Suite struct CheckRoundTests {
    func names(_ effects: [CheckRound.Effect]) -> [String] {
        effects.map { effect in
            switch effect {
            case .history: "history"
            case .infrastructure: "infrastructure"
            case .ended: "ended"
            case .suppressed: "suppressed"
            case .escalated: "escalated"
            case .newAlerts: "new"
            case .resolved: "resolved"
            case .reminders: "reminders"
            case .outages: "outages"
            }
        }
    }

    @Test("#21: a fired then resolved alert yields notify, remind and history effects in order") func round() throws {
        var config = Config(sources: [prod], notifyResolved: true, notifyOffline: true, remindMinutes: 30)
        config.mutes = [Mute(sourceID: prod.id, alertName: "Old", until: now.addingTimeInterval(-1))]
        var state = CheckRound.State(config: config, snapshot: Snapshot(sources: [SourceSnapshot(source: prod)]))
        func run(_ result: Result<SourceResult, Error>, at time: Date) -> [CheckRound.Effect] {
            CheckRound.apply([prod.id: .checked(result)], polled: [prod], started: time, generation: state.eventGeneration, to: &state, now: time)
        }

        var t = now
        #expect(run(.success(SourceResult()), at: t).isEmpty, "first check is the baseline: nothing to say")
        #expect(state.config.mutes.isEmpty, "expired mute cleared")
        #expect(state.snapshot.checkedAt == t && state.snapshot.sources[0].lastSuccess == t)

        t += 60
        let fired = run(.success(SourceResult(alerts: [critical])), at: t)
        #expect(names(fired) == ["history", "infrastructure", "new"], "fired")
        if case .history(let events) = fired.first { #expect(events.map(\.kind) == [.fired] && events[0].sourceID == prod.id) }
        if case .newAlerts(let items) = fired.last { #expect(items.map(\.alert.id) == [critical.id]) }
        #expect(state.recentEvents.count == 1, "recent events kept for flap counts")

        t += 30 * 60
        let reminded = run(.success(SourceResult(alerts: [critical])), at: t)
        #expect(names(reminded) == ["reminders"], "critical still firing after the interval")

        t += 60
        let resolved = run(.success(SourceResult()), at: t)
        #expect(names(resolved) == ["history", "infrastructure", "ended", "resolved"], "resolved")
        #expect(state.snapshot.sources[0].resolved.map(\.alert.id) == [critical.id] && state.lastReminded.isEmpty)

        t += 60
        #expect(run(.failure(FetchError.http(502)), at: t).isEmpty, "one failure is not an outage")
        t += 60
        let down = run(.failure(FetchError.http(502)), at: t)
        #expect(names(down) == ["outages"], "two failures in a row")
        if case let .outages(downSources, up, withdraw) = down.first {
            #expect(downSources.map(\.id) == [prod.id] && up.isEmpty && withdraw.isEmpty)
        }
    }

    @Test("Snoozed alerts and paused sources stay quiet; a changed connection is skipped") func quiet() {
        var config = Config(sources: [prod])
        config.mutes = [Mute(sourceID: prod.id, alertName: critical.name, until: now.addingTimeInterval(3600))]
        var baseline = SourceSnapshot(source: prod); baseline.lastSuccess = now.addingTimeInterval(-30); baseline.lastAttempt = baseline.lastSuccess
        var state = CheckRound.State(config: config, snapshot: Snapshot(sources: [baseline]))
        let effects = CheckRound.apply([prod.id: .checked(.success(SourceResult(alerts: [critical])))], polled: [prod], started: now,
                                       generation: state.eventGeneration, to: &state, now: now)
        #expect(!names(effects).contains("new") && names(effects).contains("history"), "snoozed: recorded, not notified")
        #expect(state.snapshot.sources[0].alerts[0].isSnoozed(now: now), "snooze applied to the snapshot")

        _ = CheckRound.apply([prod.id: .paused("VPN required")], polled: [prod], started: now, generation: state.eventGeneration, to: &state, now: now)
        #expect(state.snapshot.sources[0].pausedReason == "VPN required")

        var moved = prod; moved.url = "https://other.example.com"
        state.config.sources = [moved]
        let before = state.snapshot.sources[0]
        _ = CheckRound.apply([prod.id: .checked(.success(SourceResult()))], polled: [prod], started: now, generation: state.eventGeneration, to: &state, now: now)
        #expect(state.snapshot.sources[0].alerts == before.alerts, "an answer from the old URL is dropped")
    }
}

extension CheckRoundTests {
    @Test("#28 and #29: quiet hours defer reminders and still withdraw announced outages")
    func quietHours() {
        let calendar = Calendar.current
        let t = calendar.startOfDay(for: now) + 10 * 3600
        let quiet = QuietHours(start: 9 * 60, end: 11 * 60, allowCritical: false)
        let key = Reminders.key(prod.id, critical.id)
        let config = Config(sources: [prod], quietHours: quiet, notifyOffline: true, remindMinutes: 30)
        var state = CheckRound.State(config: config, snapshot: snapshot([ok(prod, [critical])]), lastReminded: [key: t - 3600])
        func run(_ result: Result<SourceResult, Error>, at time: Date) -> [CheckRound.Effect] {
            CheckRound.apply([prod.id: .checked(result)], polled: [prod], started: time,
                             generation: state.eventGeneration, to: &state, now: time)
        }
        let success = Result<SourceResult, Error>.success(SourceResult(alerts: [critical]))
        let failure = Result<SourceResult, Error>.failure(FetchError.http(503))
        #expect(!names(run(success, at: t)).contains("reminders"))
        #expect(state.lastReminded[key] == t - 3600)
        #expect(!names(run(failure, at: t + 60)).contains("outages"))
        #expect(!names(run(failure, at: t + 120)).contains("outages"))
        #expect(!names(run(success, at: t + 180)).contains("outages"))
        #expect(names(run(success, at: t + 7200)).contains("reminders"))
        #expect(state.lastReminded[key] == t + 7200)

        _ = run(failure, at: t + 7260)
        #expect(names(run(failure, at: t + 7320)).contains("outages"))
        state.config.quietHours = QuietHours(start: 12 * 60, end: 13 * 60)
        let recovery = run(success, at: t + 7380)
        if case let .outages(down, up, withdraw) = recovery.last {
            #expect(down.isEmpty && up.isEmpty && withdraw.map(\.id) == [prod.id])
        } else {
            Issue.record("Expected an outage withdrawal")
        }
    }
}
