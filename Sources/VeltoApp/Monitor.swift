import Foundation
import VeltoCore

/// Owns the config and the snapshot: polls each source on its own interval and writes the snapshot that
/// the menu and every CLI integration read.
@MainActor
final class Monitor: ObservableObject {
    @Published private(set) var config: Config
    @Published private(set) var snapshot: Snapshot
    @Published private(set) var isRefreshing = false
    /// Set when config.json exists but can't be read; the file is then left alone rather than overwritten.
    @Published private(set) var configError: String?
    /// Writes that failed, by file ("config.json", "Keychain"), for the banner in Settings. A file's entry
    /// goes when a later write of it succeeds.
    @Published private(set) var writeFailures: [String: String] = [:]
    /// Lines from the Pulse import that need the user's attention, shown once in Settings.
    @Published var importNotes: [String] = []
    /// The result of the last upstream silence, shown for 10 seconds with an Undo.
    @Published private(set) var silenceNotice: SilenceNotice?

    struct SilenceNotice: Equatable, Identifiable {
        let id = UUID()
        let sourceID: UUID
        /// Set on success: what Undo expires.
        let silenceID: String?
        let message: String
        var isError: Bool { silenceID == nil }
    }

    /// Alerts that started firing since the previous successful check of their source.
    var onNewAlerts: (([(source: SourceSnapshot, alert: Alert)]) -> Void)?
    /// Alerts that stopped firing, when the user asked to hear about it.
    var onResolvedAlerts: (([(source: SourceSnapshot, alert: Alert)]) -> Void)?
    /// Every alert that stopped firing, notifiable or not: its delivered notification is now out of date.
    var onEndedAlerts: (([(source: SourceSnapshot, alert: Alert)]) -> Void)?
    var onCheckBreaches: (([CheckRound.Item], [CheckRound.Item]) -> Void)?
    /// Critical alerts still firing after the reminder interval.
    var onReminders: (([(source: SourceSnapshot, alert: Alert)]) -> Void)?
    /// Sources that went unreachable for two checks in a row, and ones that came back.
    var onOutages: ((_ down: [SourceSnapshot], _ up: [SourceSnapshot], _ withdraw: [SourceSnapshot]) -> Void)?
    var onEscalatedAlerts: (([CheckRound.Item]) -> Void)?
    var onInfrastructureEvents: (([InfrastructureEvent]) -> Void)?

    private var timer: Timer?
    private var pendingRefresh: Task<Void, Never>?
    private var pendingNetworkRefresh: Task<Void, Never>?
    /// The last hour of history, kept in memory for flap counts instead of re-reading the file each check.
    private var recentEvents: [HistoryEvent] = []
    private var lastPrune = Date.distantPast
    private var refreshQueued: Set<UUID> = []
    private var refreshWaiters: [CheckedContinuation<Bool, Never>] = []
    private var inFlight: Set<UUID> = []
    private var pendingEditorConfig: Task<Void, Never>?
    private var pendingSecretDeletes: Set<UUID> = []
    private var pendingEditorSecrets: [UUID: (value: String, write: Task<Void, Never>)] = [:]
    private var lastReminded: [String: Date] = [:]
    /// What `state.json` holds, so it is written only when the reminder map changes.
    private var savedReminded: [String: Date] = [:]
    private var outages = OutageTracker()
    private var pauseTimer: Timer?
    /// When each source's last check started. Not `lastAttempt`: a paused source never gets one, and
    /// would otherwise be retried on every tick.
    private var lastPolled: [UUID: Date] = [:]
    private var eventBaselines: [UUID: Date] = [:]
    private var eventGeneration = UUID()

    init() {
        var saved: Config?
        var loadError: String?
        do { saved = try Store.loadConfig() } catch {
            loadError = "config.json could not be read: \(error.localizedDescription)"
        }
        let config = saved ?? Config()
        self.config = config
        snapshot = Store.loadSnapshot() ?? Snapshot(refreshSeconds: config.refreshSeconds)
        configError = loadError
        // First launch for a Pulse user: bring their sources along instead of starting empty.
        if saved == nil, configError == nil, FileManager.default.fileExists(atPath: Store.pulseConfigURL.path) {
            importFromPulse()
        }
        recentEvents = History.load(since: Date().addingTimeInterval(-History.flapWindow))
        savedReminded = Store.loadState().lastReminded
        lastReminded = Reminders.seed(snapshot.sources, now: Date(), keeping: savedReminded)
        // With an unreadable config the sources are unknown: keep the cached snapshot instead of emptying it,
        // and keep every Keychain item.
        if configError == nil {
            reconcile()
            if saved != nil {
                persist("Keychain") { try Secrets.sweep(keeping: Set(config.sources.filter(\.usesStoredSecret).map(\.id))) }
            }
        }
        schedulePauseEnd()
    }

    #if DEBUG
    /// Fixed data for snapshot rendering; touches no files.
    init(preview config: Config, snapshot: Snapshot) {
        self.config = config
        self.snapshot = snapshot
    }
    #endif

    func start() {
        schedule()
        refresh()
    }

    /// Checks every source (Check Now, waking, a config edit). A source already checking runs again
    /// after its result arrives, so a config edit mid-check is still picked up.
    func refresh() {
        if !refreshWaiters.isEmpty { return }
        let sources = config.sources.filter(\.isActive)
        refreshQueued.formUnion(sources.map(\.id).filter(inFlight.contains))
        check(sources.filter { !inFlight.contains($0.id) })
    }

    /// CLI requests wait for a new check, including any sources that are already checking.
    func refreshAndWait() async -> Bool {
        await withCheckedContinuation { continuation in
            refreshWaiters.append(continuation)
            startWaitingRefresh()
        }
    }

    private func startWaitingRefresh() {
        guard inFlight.isEmpty, !refreshWaiters.isEmpty else { return }
        let waiting = refreshWaiters
        refreshWaiters.removeAll()
        let sources = config.sources.filter(\.isActive)
        refreshQueued.subtract(sources.map(\.id))
        check(sources, waiting: waiting)
    }

    /// The scheduler tick picks up any due source that is not already checking.
    private func refreshDue() {
        guard refreshWaiters.isEmpty else { return }
        check(config.dueSources(lastPolled: lastPolled, inFlight: inFlight, now: Date(), retryDeadlines: retryDeadlines))
    }

    private var retryDeadlines: [UUID: Date] {
        Dictionary(snapshot.sources.compactMap { source in source.retryUntil.map { (source.id, $0) } },
                   uniquingKeysWith: max)
    }

    private func check(_ requested: [Source], waiting: [CheckedContinuation<Bool, Never>] = []) {
        let started = Date()
        let deadlines = retryDeadlines
        let sources = requested.filter { (deadlines[$0.id] ?? .distantPast) <= started }
        guard !sources.isEmpty else {
            for waiter in waiting { waiter.resume(returning: false) }
            return
        }
        let generation = eventGeneration
        for source in sources { lastPolled[source.id] = started }
        inFlight.formUnion(sources.map(\.id))
        if !isRefreshing { isRefreshing = true }
        Task {
            await withTaskGroup(of: (Source, CheckRound.Outcome).self) { group in
                for source in sources {
                    group.addTask {
                        if let condition = source.requires, !(await NetworkGate.satisfied(condition)) {
                            return (source, .paused(condition.pausedReason))
                        }
                        do {
                            let credentials = try await Secrets.credentials(for: source)
                            return (source, .checked(.success(try await Fetcher.fetch(for: source, credentials: credentials))))
                        } catch {
                            return (source, .checked(.failure(error)))
                        }
                    }
                }
                var newAlerts: [CheckRound.Item] = []
                var remaining = sources.count
                var applied = true
                var saved = false
                for await (source, result) in group {
                    remaining -= 1
                    let now = Date()
                    if !waiting.isEmpty {
                        let current = config.sources.first { $0.id == source.id && $0.isActive }
                        if current.map({ Source.connectionChanged(source, $0) }) != false {
                            applied = false
                        }
                    }
                    saved = apply([source.id: result], polled: [source], started: started, generation: generation,
                                  at: now, includeReminders: remaining == 0, newAlerts: &newAlerts)
                    inFlight.remove(source.id)
                    if refreshWaiters.isEmpty, refreshQueued.remove(source.id) != nil,
                       let current = config.sources.first(where: { $0.id == source.id && $0.isActive }) {
                        check([current])
                    }
                    if inFlight.isEmpty { isRefreshing = false }
                }
                for waiter in waiting { waiter.resume(returning: applied && saved) }
                startWaitingRefresh()
            }
        }
    }

    /// A network change: re-check soon, so a paused source resumes (or pauses) without waiting for the timer.
    /// Debounced, since joining a VPN fires several path updates in a row.
    func networkChanged() {
        guard config.sources.contains(where: { $0.requires != nil }) else { return }
        pendingNetworkRefresh?.cancel()
        pendingNetworkRefresh = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { refresh() }
        }
    }

    func resetEventBaselines() {
        eventBaselines.removeAll()
        eventGeneration = UUID()
    }

    func isCurrent(_ event: InfrastructureEvent, at now: Date) -> Bool {
        guard let baseline = eventBaselines[event.sourceID], event.at >= baseline,
              let source = config.sources.first(where: { $0.id == event.sourceID && $0.isActive }),
              let current = snapshot.sources.first(where: { $0.id == event.sourceID }),
              InfrastructureEvent.isFresh(current, maximumGap: CheckRound.eventGap(for: source, in: config), at: now) else { return false }
        return current.alerts.contains { $0.id == event.alert.id } == (event.kind == .fired)
    }

    private func apply(_ results: [UUID: CheckRound.Outcome], polled: [Source], started: Date, generation: UUID,
                       at now: Date, includeReminders: Bool, newAlerts: inout [CheckRound.Item]) -> Bool {
        var round = CheckRound.State(config: config, snapshot: snapshot, recentEvents: recentEvents, lastReminded: lastReminded,
                                     outages: outages, eventBaselines: eventBaselines, eventGeneration: eventGeneration)
        let effects = CheckRound.apply(results, polled: polled, started: started, generation: generation,
                                       to: &round, now: now, includeReminders: includeReminders)
        if config != round.config { config = round.config }
        if snapshot != round.snapshot { snapshot = round.snapshot }
        recentEvents = round.recentEvents
        lastReminded = round.lastReminded
        outages = round.outages
        eventBaselines = round.eventBaselines
        for case .history(let events) in effects { persist("history.jsonl") { try History.append(events) } }
        if now.timeIntervalSince(lastPrune) > 3600 {
            lastPrune = now
            persist("history.jsonl") { try History.prune(now: now) }
        }
        let savedSnapshot = save()
        if lastReminded != savedReminded, persist("state.json", { try Store.save(AppState(lastReminded: lastReminded)) }) {
            savedReminded = lastReminded
        }
        for case .newAlerts(let items) in effects { newAlerts += items }
        if includeReminders, !newAlerts.isEmpty {
            let current = newAlerts.compactMap { item -> CheckRound.Item? in
                guard let source = snapshot.sources.first(where: { $0.id == item.source.id }), !source.isOffline,
                      let alert = source.firing(now: now).first(where: { $0.id == item.alert.id && $0.firstSeen == item.alert.firstSeen }),
                      config.shouldNotify(alert, sourceID: source.id, now: now) else { return nil }
                return (source, alert)
            }
            if !current.isEmpty { onNewAlerts?(current) }
        }
        for effect in effects {
            switch effect {
            case .history: break
            case .infrastructure(let events): onInfrastructureEvents?(events)
            case .ended(let items), .suppressed(let items): onEndedAlerts?(items)
            case .escalated(let items): onEscalatedAlerts?(items)
            case .newAlerts: break
            case .resolved(let items): onResolvedAlerts?(items)
            case .reminders(let items): onReminders?(items)
            case .checkBreaches(let started, let ended): onCheckBreaches?(started, ended)
            case let .outages(down, up, withdraw): onOutages?(down, up, withdraw)
            }
        }
        return savedSnapshot
    }

    private func applyMutes(now: Date = Date()) {
        for index in snapshot.sources.indices { Snooze.apply(config.mutes, to: &snapshot.sources[index], now: now) }
    }

    /// Snoozes one alert, or every alert with its name in that source, until `until`. Local only.
    func snooze(_ alert: Alert, in sourceID: UUID, scope: Snooze.Scope, until: Date) {
        Snooze.set(&config.mutes, alert: alert, in: sourceID, scope: scope, until: until)
        applyMutes()
        save()
    }

    /// A snooze from the custom editor: every alert of the source the matchers pick, until a time or
    /// until none of them fires any more.
    func snooze(matchers: [LabelMatcher], in sourceID: UUID, until: Date, untilResolved: Bool) {
        let name = matchers.first { $0.name == "alertname" && $0.op == .equal }?.value ?? matchers.text
        config.mutes.append(Mute(sourceID: sourceID, alertName: name, until: until, matchers: matchers, untilResolved: untilResolved))
        applyMutes()
        save()
    }

    /// An upstream silence from the custom editor. Returns the error to show, or nil on success.
    func silence(matchers: [LabelMatcher], in sourceID: UUID, until: Date, comment: String) async -> String? {
        do {
            _ = try await createSilence(matchers: matchers, in: sourceID, until: until, comment: comment)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Creates the silence upstream, shows the Undo notice and checks again. Returns the silence id.
    func createSilence(matchers: [LabelMatcher], in sourceID: UUID, until: Date, comment: String) async throws -> String {
        guard let source = config.sources.first(where: { $0.id == sourceID }) else { throw ControlError("source not found") }
        let credentials = try await Secrets.credentials(for: source)
        guard let request = SilenceRequest.make(source: source, matchers: matchers, until: until, comment: comment,
                                                user: NSUserName(), credentials: credentials) else { throw FetchError.invalidURL }
        let id = try SilenceRequest.silenceID(from: try await Fetcher.send(request, for: source))
        notify(SilenceNotice(sourceID: sourceID, silenceID: id, message: "Silenced until \(Format.until(until))"))
        refresh()
        return id
    }

    /// Lifts every snooze that covers this alert, whether set on the alert or on its name.
    func unsnooze(_ alert: Alert, in sourceID: UUID) {
        config.mutes.removeAll { $0.matches(alert, in: sourceID) }
        applyMutes()
        save()
    }

    /// Removes snoozes by id, or all of them when `ids` is nil. For the Snoozed list in Settings.
    func removeMutes(_ ids: Set<UUID>? = nil) {
        config.mutes.removeAll { ids?.contains($0.id) ?? true }
        applyMutes()
        save()
    }

    /// Snoozes every alert firing right now, in one source or everywhere. The "I'm on it" button.
    func snoozeAll(in sourceID: UUID? = nil, until: Date) {
        let now = Date()
        let items = snapshot.sources.filter { sourceID == nil || $0.id == sourceID }.flatMap { source in
            source.firing(now: now).map { NotificationAlert(sourceID: source.id, alertID: $0.id, name: $0.name) }
        }
        snoozeBatch(items, until: until)
    }

    func snoozeBatch(_ items: [NotificationAlert], until: Date) {
        guard !items.isEmpty else { return }
        let sources = Dictionary(snapshot.sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for item in items {
            guard let alert = sources[item.sourceID]?.alerts.first(where: { $0.id == item.alertID }) else { continue }
            Snooze.set(&config.mutes, alert: alert, in: item.sourceID, scope: .alert, until: until)
        }
        applyMutes()
        save()
    }

    /// One-off do-not-disturb. Nil resumes. Counts and the menu keep updating.
    func pauseNotifications(until: Date?) {
        config.notificationsPausedUntil = until
        save()
        schedulePauseEnd()
    }

    /// Republishes when the pause ends, so the menu's banner goes away on time and not at the next check.
    private func schedulePauseEnd() {
        pauseTimer?.invalidate()
        guard let until = config.notificationsPausedUntil, until > Date() else { return }
        pauseTimer = RunLoopTimer.schedule(interval: until.timeIntervalSinceNow + 1, repeats: false) { [weak self] in
            guard let self, !config.notificationsPaused() else { return }
            config.notificationsPausedUntil = nil
            save()
        }
    }

    /// Turns a source on or off without losing its settings.
    func setEnabled(_ enabled: Bool, source id: UUID) {
        update { config in
            if let index = config.sources.firstIndex(where: { $0.id == id }) { config.sources[index].enabled = enabled }
        }
    }

    /// Moves a source up (-1) or down (+1) in the list, the menu and the CLI.
    func move(source id: UUID, by offset: Int) {
        update { config in
            guard let index = config.sources.firstIndex(where: { $0.id == id }) else { return }
            let target = index + offset
            guard config.sources.indices.contains(target) else { return }
            config.sources.swapAt(index, target)
        }
    }

    /// A copy with a new id, its secret copied too, so a second tenant or environment is one edit away.
    @discardableResult
    func duplicate(source id: UUID) -> Source? {
        guard let index = config.sources.firstIndex(where: { $0.id == id }) else { return nil }
        var copy = config.sources[index]
        copy.id = UUID()
        copy.name = (copy.name.isEmpty ? copy.displayName : copy.name) + " copy"
        if copy.usesStoredSecret {
            persist("Keychain") { if let secret = try Secrets.read(id) { try Secrets.write(secret, for: copy.id) } }
        }
        update { $0.sources.insert(copy, at: index + 1) }
        return copy
    }

    /// Adds sources from a backup. Returns the new ones; those that `Backup.needsReview` are switched off.
    func importSources(_ data: Data) throws -> [Source] {
        let added = try Backup.sources(from: data, existing: config.sources)
        if !added.isEmpty { update { $0.sources += added } }
        return added
    }

    /// Every settings change goes through here: save, re-align the snapshot, and check again shortly.
    /// The delay lets someone finish typing a URL before it is tried.
    func update(debounceSave: Bool = false, _ change: (inout Config) -> Void) {
        let old = config
        change(&config)
        guard config != old else { return }
        let active = Set(config.sources.filter(\.isActive).map(\.id))
        let dropped = snapshot.sources.filter { !active.contains($0.id) }
        let at = Date()
        let closed = History.closingEvents(for: dropped, at: at)
        if !closed.isEmpty {
            onEndedAlerts?(dropped.flatMap { source in source.alerts.map { (source, $0) } })
            onCheckBreaches?([], dropped.flatMap { source in
                source.checks.filter { $0.state.isBreach }.map { (source, $0.alertDetails) }
            })
            persist("history.jsonl") { try History.append(closed) }
            recentEvents += closed
        }
        let secretUsers = Set(config.sources.filter(\.usesStoredSecret).map(\.id))
        pendingSecretDeletes.subtract(secretUsers)
        for previous in old.sources where previous.usesStoredSecret && !secretUsers.contains(previous.id) {
            cancelEditorSecret(for: previous.id)
            pendingSecretDeletes.insert(previous.id)
        }
        for source in config.sources {
            guard let before = old.sources.first(where: { $0.id == source.id }) else { continue }
            if Source.serverChanged(before, source) || before.auth != source.auth { cancelEditorSecret(for: source.id) }
            if before.auth == .browser, source.auth != .browser || Source.serverChanged(before, source) {
                BrowserSignIn.removeData(for: source.id)
            }
            if Source.connectionChanged(before, source),
               let index = snapshot.sources.firstIndex(where: { $0.id == source.id }) {
                // Alerts from the old URL must not show up as if they came from the new one.
                snapshot.sources[index] = SourceSnapshot(source: source)
                let id = source.id
                eventBaselines[id] = nil
                Task { await DefaultBranchCache.shared.clear(id) }
            }
        }
        for removed in old.sources where !config.sources.contains(where: { $0.id == removed.id }) {
            cancelEditorSecret(for: removed.id)
            pendingSecretDeletes.insert(removed.id)
            if removed.kind == .servicenow || removed.auth == .browser { BrowserSignIn.removeData(for: removed.id) }
            config.mutes.removeAll { $0.sourceID == removed.id }
            outages.forget(removed.id)
        }
        for source in config.sources where !source.enabled { outages.forget(source.id) }
        if debounceSave {
            pendingEditorConfig?.cancel()
            pendingEditorConfig = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                self?.flushEditorConfig()
            }
        } else {
            pendingEditorConfig?.cancel()
            pendingEditorConfig = nil
        }
        reconcile()
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        pendingRefresh = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if !Task.isCancelled { refresh() }
        }
    }

    func importFromPulse() {
        guard let text = try? String(contentsOf: Store.pulseConfigURL, encoding: .utf8) else { return }
        let result = PulseImport(toml: text)
        let (imported, secrets) = result.added(existing: config.sources)
        let added = imported.map { source in
            var source = source
            if Backup.needsReview(source) { source.enabled = false }
            return source
        }
        for (id, secret) in secrets { persist("Keychain") { try Secrets.write(secret, for: id) } }
        if config.sources.isEmpty { config.refreshSeconds = result.config.refreshSeconds }
        config.sources += added
        importNotes = ["Imported \(Format.count(added.count, "source")) from Pulse."] + result.notes
        reconcile()
    }

    /// One snapshot entry per configured source, in config order, keeping what is known about each.
    /// Sources still being filled in stay out of the snapshot: a half-typed URL is not "offline".
    private func reconcile() {
        var next = snapshot
        next.refreshSeconds = config.shortestInterval
        next.disabledSources = config.sources.allSatisfy { !$0.enabled } ? config.sources.count : 0
        let active = config.sources.filter(\.isActive)
        let ids = Set(active.map(\.id))
        eventBaselines = eventBaselines.filter { ids.contains($0.key) }
        next.sources = active.map { source in
            guard var existing = snapshot.sources.first(where: { $0.id == source.id }) else { return SourceSnapshot(source: source) }
            existing.name = source.displayName
            existing.kind = source.kind
            existing.countInMenuBar = source.countInMenuBar
            existing.menuBarMinSeverity = source.menuBarMinSeverity
            return existing
        }
        if snapshot != next { snapshot = next }
        lastPolled = lastPolled.filter { ids.contains($0.key) }
        save()
    }

    @discardableResult
    private func save() -> Bool {
        // A broken config is left for the user to fix; saving would replace it with defaults, and the
        // snapshot with one for no sources.
        guard configError == nil else { return false }
        if pendingEditorConfig == nil { saveConfig() }
        return persist("snapshot.json") { try Store.save(snapshot) }
    }

    private func flushEditorConfig() {
        guard pendingEditorConfig != nil else { return }
        pendingEditorConfig?.cancel()
        pendingEditorConfig = nil
        saveConfig()
    }

    private func saveConfig() {
        guard configError == nil, persist("config.json", { try Store.save(config) }), !pendingSecretDeletes.isEmpty else { return }
        // Keep credentials until the new configuration has been saved successfully.
        persist("Keychain cleanup") {
            for id in Array(pendingSecretDeletes) {
                try Secrets.delete(id)
                pendingSecretDeletes.remove(id)
            }
        }
    }

    func queueEditorSecret(_ value: String, for id: UUID) {
        pendingEditorSecrets[id]?.write.cancel()
        let write = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            self?.flushEditorSecret(for: id)
        }
        pendingEditorSecrets[id] = (value, write)
    }

    func cancelEditorSecret(for id: UUID) {
        pendingEditorSecrets.removeValue(forKey: id)?.write.cancel()
    }

    func flushEditorSecret(for id: UUID) {
        guard let value = pendingEditorSecrets[id]?.value else { return }
        cancelEditorSecret(for: id)
        if persist("Keychain", { try Secrets.write(value, for: id) }) {
            Task { await DefaultBranchCache.shared.clear(id) }
            scheduleRefresh()
        }
    }

    func flushEditorWrites() {
        flushEditorConfig()
        for id in Array(pendingEditorSecrets.keys) { flushEditorSecret(for: id) }
    }

    /// Runs one write. A failure is logged and kept for the Settings banner instead of being dropped;
    /// the next success of the same write clears it. Returns whether it succeeded.
    @discardableResult
    func persist(_ name: String, _ write: () throws -> Void) -> Bool {
        do {
            try write()
            if writeFailures[name] != nil { writeFailures[name] = nil }
            return true
        } catch {
            let message = error is KeychainError ? (error as? LocalizedError)?.errorDescription ?? "Keychain write failed"
                : Store.writeFailure(error, file: name)
            NSLog("Velto: %@", message)
            if writeFailures[name] != message { writeFailures[name] = message }
            return false
        }
    }

    /// One short tick for all sources instead of a timer per source: intervals can change at any time,
    /// and a tick only does work when something is due.
    private func schedule() {
        timer?.invalidate()
        timer = RunLoopTimer.schedule(interval: Config.schedulerTick, repeats: true, tolerance: 1) { [weak self] in
            self?.refreshDue()
        }
    }

    /// Creates an Alertmanager silence matching exactly this alert's labels. Checks again on success,
    /// so the alert leaves the list as soon as the server agrees.
    func silence(_ alert: Alert, in sourceID: UUID, until: Date) async {
        guard let source = config.sources.first(where: { $0.id == sourceID }) else { return }
        do {
            let credentials = try await Secrets.credentials(for: source)
            guard let request = SilenceRequest.make(source: source, alert: alert, until: until, user: NSUserName(), credentials: credentials) else {
                throw FetchError.invalidURL
            }
            let id = try SilenceRequest.silenceID(from: try await Fetcher.send(request, for: source))
            notify(SilenceNotice(sourceID: sourceID, silenceID: id, message: "Silenced until \(Format.until(until))"))
            refresh()
        } catch {
            notify(SilenceNotice(sourceID: sourceID, silenceID: nil, message: error.localizedDescription))
        }
    }

    /// Undo: expires the silence upstream and checks again.
    func expireSilence(_ id: String, in sourceID: UUID) async {
        do {
            try await expire(silence: id, in: sourceID)
        } catch {
            notify(SilenceNotice(sourceID: sourceID, silenceID: nil, message: "Undo failed · " + error.localizedDescription))
        }
    }

    func expire(silence id: String, in sourceID: UUID) async throws {
        guard let source = config.sources.first(where: { $0.id == sourceID }) else { throw ControlError("source not found") }
        let credentials = try await Secrets.credentials(for: source)
        guard let request = SilenceRequest.expire(source: source, id: id, credentials: credentials) else { throw FetchError.invalidURL }
        _ = try await Fetcher.send(request, for: source)
        silenceNotice = nil
        refresh()
    }

    /// Adds the source, or replaces the one with the same id. From the CLI; the editor edits in place.
    /// A move to another scheme, host or port deletes the stored secret: it was meant for the old server.
    /// Throws when the source is invalid (see `Source.validate()`); otherwise it is saved normalized.
    func save(source: Source) throws {
        let saved = config.sources.first { $0.id == source.id }
        let source = try source.validated(old: saved)
        if let old = saved, Source.serverChanged(old, source) {
            try Secrets.delete(source.id)
        }
        update { config in
            if let index = config.sources.firstIndex(where: { $0.id == source.id }) { config.sources[index] = source }
            else { config.sources.append(source) }
        }
    }

    func remove(source id: UUID) {
        update { $0.sources.removeAll { $0.id == id } }
    }

    /// The global settings from `other`; sources and snoozes stay as they are.
    func applySettings(from other: Config) {
        update { config in
            config.refreshSeconds = other.refreshSeconds
            config.notifyResolved = other.notifyResolved
            config.quietHours = other.quietHours
            config.notifyMinimum = other.notifyMinimum
            config.notifyOffline = other.notifyOffline
            config.remindMinutes = other.remindMinutes
            config.sound = other.sound
        }
    }

    private func notify(_ notice: SilenceNotice) {
        silenceNotice = notice
        Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if silenceNotice?.id == notice.id { silenceNotice = nil }
        }
    }

    /// For a pinned query's "Test" in Settings: its current value, nothing saved.
    nonisolated static func test(_ query: PinnedQuery, on source: Source) async -> Check {
        do { return await Fetcher.check(query, for: source, credentials: try await Secrets.credentials(for: source)) }
        catch { return query.check(error: error.localizedDescription) }
    }

    /// For "Add from your repositories": the user's recently active repos on a CI source's host.
    nonisolated static func repositories(for source: Source) async throws -> [RepoChoice] {
        guard let host = source.kind.integration as? any RepoHost else { return [] }
        return try await host.repositories(source, credentials: try await Secrets.credentials(for: source))
    }

    /// For "Test connection" in Settings: one source, nothing saved.
    nonisolated static func test(_ source: Source) async -> Result<SourceResult, Error> {
        do { return .success(try await Fetcher.fetch(for: source, credentials: try await Secrets.credentials(for: source))) }
        catch { return .failure(error) }
    }
}
