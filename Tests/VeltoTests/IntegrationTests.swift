import Foundation
import Testing
@testable import VeltoCore

@Suite struct IntegrationTests {
    @Test("Grafana alert and silence requests use the selected data source and org (#35)") func grafanaAlertmanagerRequests() throws {
        let builtIn = Source(kind: .grafana, url: "https://g.example.com/grafana")
        #expect(builtIn.alertsURL()?.path == "/grafana/api/alertmanager/grafana/api/v2/alerts")
        #expect(builtIn.request(credentials: Credentials())?.value(forHTTPHeaderField: "X-Grafana-Org-Id") == nil)

        let grafana = Source(kind: .grafana, url: builtIn.url, orgID: " 2 ", datasourceUID: "AM-prod_1")
        let request = try #require(grafana.request(credentials: Credentials()))
        #expect(request.url?.path == "/grafana/api/alertmanager/AM-prod_1/api/v2/alerts")
        #expect(request.value(forHTTPHeaderField: "X-Grafana-Org-Id") == "2")
        #expect(request.value(forHTTPHeaderField: "X-Scope-OrgID") == nil)

        let alert = Alert(id: "a", name: "Down", severity: .critical, labels: ["alertname": "Down"])
        let silence = try #require(SilenceRequest.make(source: grafana, alert: alert, until: now + 60, now: now, user: "Test"))
        #expect(silence.url?.path == "/grafana/api/alertmanager/AM-prod_1/api/v2/silences")
        #expect(silence.value(forHTTPHeaderField: "X-Grafana-Org-Id") == "2")
        let undo = SilenceRequest.expire(source: grafana, id: "s")
        #expect(undo?.url?.path == "/grafana/api/alertmanager/AM-prod_1/api/v2/silence/s")
        #expect(undo?.value(forHTTPHeaderField: "X-Grafana-Org-Id") == "2")

        let alertmanager = Source(kind: .alertmanager, url: "https://am.example.com", orgID: "tenant", datasourceUID: "ignored")
        #expect(alertmanager.alertmanagerBase == "https://am.example.com")
        let direct = try #require(alertmanager.request(credentials: Credentials()))
        #expect(direct.value(forHTTPHeaderField: "X-Scope-OrgID") == "tenant")
        #expect(direct.value(forHTTPHeaderField: "X-Grafana-Org-Id") == nil)
    }

    @Test("Grafana settings decode from old configs and validate before making requests (#35)") func grafanaSourceSettings() throws {
        let old = Data(#"{"sources":[{"kind":"grafana","url":"https://g.example.com"}]}"#.utf8)
        let config = try Store.decoder.decode(Config.self, from: old)
        let builtIn = try #require(config.sources.first)
        #expect(builtIn.datasourceUID.isEmpty && builtIn.isComplete)
        var grafana = builtIn
        grafana.orgID = "2"
        grafana.datasourceUID = "am-prod"
        let saved = try builtIn.applying(edit: builtIn, grafana).validated()
        #expect(saved == grafana && Source.connectionChanged(builtIn, saved))
        #expect(try Store.decoder.decode(Source.self, from: Store.encoder.encode(saved)) == saved)

        for invalid in ["am/prod", "am%2Fprod", ".", "am prod", "ä"] {
            grafana.datasourceUID = invalid
            #expect(!grafana.isComplete)
            #expect(grafana.alertsURL() == nil && grafana.alertmanagerBase == nil)
            #expect(throws: SourceError.self) { try grafana.validated() }
        }

        var other = saved
        other.kind = .alertmanager
        #expect(other.normalized().datasourceUID.isEmpty && other.normalized().orgID == "2")
    }

    @Test("Backups keep distinct Grafana data sources at the same URL (#35)") func grafanaBackup() throws {
        let first = Source(kind: .grafana, url: "https://g.example.com", datasourceUID: "primary")
        let second = Source(kind: .grafana, url: first.url, datasourceUID: "secondary")
        let duplicate = Source(kind: .grafana, url: first.url, datasourceUID: first.datasourceUID)
        let backup = try Store.encoder.encode(Config(sources: [second, duplicate]))
        #expect(try Backup.sources(from: backup, existing: [first]) == [second])
    }

    @Test("Alerting sources accept pasted UI links (#79, #80)") func pastedAlertingURLs() {
        #expect(SourceKind.alertmanager.integration.normalize("https://am.example.com/#/alerts?silenced=false") == "https://am.example.com")
        #expect(SourceKind.grafana.integration.normalize("https://g.example.com/grafana/alerting/list?view=state") == "https://g.example.com/grafana")
        for route in ["query?g0.expr=up", "targets", "rules", "service-discovery", "status"] {
            #expect(SourceKind.prometheus.integration.normalize("https://prom.example.com/\(route)") == "https://prom.example.com")
        }
    }

    @Test("Alertmanager groups honor time mutes (#64)") func alertGroupMutes() throws {
        let response = Data("""
        [
          {"alerts":[
            {"labels":{"alertname":"Muted"},"fingerprint":"m","status":{"state":"active","mutedBy":["off-hours"]}},
            {"labels":{"alertname":"Active"},"fingerprint":"a","status":{"state":"active","mutedBy":["off-hours"]}},
            {"labels":{"alertname":"Suppressed"},"fingerprint":"s","status":{"state":"suppressed","mutedBy":["off-hours"]}}
          ]},
          {"alerts":[
            {"labels":{"alertname":"Active"},"fingerprint":"a","status":{"state":"active","mutedBy":[]}}
          ]}
        ]
        """.utf8)
        let result = try AlertParser.alertmanagerResult(response, grouped: true)
        #expect(result.alerts.map(\.id) == ["a"])
        #expect(Set(result.suppressedAlerts.map(\.id)) == ["m", "s"])
    }

    @Test("Statuspage group identity survives a second affected child (#51)") func statuspageGroupIdentity() throws {
        let first = Data(#"{"components":[{"id":"g","name":"API","status":"partial_outage","group":true},{"id":"a","name":"A","status":"partial_outage","group_id":"g"},{"id":"b","name":"B","status":"operational","group_id":"g"}]}"#.utf8)
        let second = Data(String(decoding: first, as: UTF8.self).replacingOccurrences(of: "operational", with: "partial_outage").utf8)
        let before = try Statuspage.parse(first)
        let after = try Statuspage.parse(second)
        #expect(before.map(\.id) == ["sp:g:g"])
        #expect(after.map(\.id) == before.map(\.id))
        let source = Source(kind: .statuspage, url: "https://status.example.com")
        let merged = SnapshotMerge.merge(previous: ok(source, before), result: .success(after), now: now)
        #expect(merged.started.isEmpty && merged.ended.isEmpty)
    }

    @Test("Integration registry and URL normalizing") func integrations() async {
        for kind in SourceKind.allCases {
            #expect(kind.integration.kind == kind, "\(kind) maps to its own integration")
            #expect(IntegrationGroup.allCases.contains(kind.group), "\(kind) has a group")
        }
        #expect(Array(SourceKind.allCases.map(\.rawValue).prefix(5)) == ["prometheus", "mimir", "grafana", "alertmanager", "probes"], "on-disk kind names unchanged")
        for kind in [SourceKind.prometheus, .mimir, .grafana, .alertmanager] {
            #expect(kind.authMethods == [.none, .bearer, .command, .basic] && kind.needsURL && !kind.checksOnly && kind.group == .alerting, "\(kind) keeps its auth methods")
        }
        #expect(SourceKind.probes.checksOnly && !SourceKind.probes.needsURL && SourceKind.probes.authMethods.isEmpty, "probes are checks only")
        #expect(SourceKind.probes.incompleteHint == "Needs a probe" && SourceKind.prometheus.incompleteHint == "Needs a URL", "incomplete hints")
        #expect(Source(kind: .probes).displayName == "Probes" && Source(kind: .prometheus).displayName == "Untitled", "default names")

        #expect(SourceKind.prometheus.integration.normalize(" https://prom.example.com/api/v1/alerts ") == "https://prom.example.com", "pasted alerts API URL")
        #expect(SourceKind.prometheus.integration.normalize("https://prom.example.com/graph?g0.expr=up") == "https://prom.example.com", "graph link with a query")
        #expect(SourceKind.prometheus.integration.normalize("https://prom.example.com/graph/") == "https://prom.example.com", "graph page")
        #expect(SourceKind.mimir.integration.normalize("https://mimir.example.com/prometheus/") == "https://mimir.example.com/prometheus", "mimir prefix kept")
        #expect(SourceKind.grafana.integration.normalize("https://g.example.com/alerting/list/") == "https://g.example.com", "grafana alert list page")
        #expect(SourceKind.alertmanager.integration.normalize("https://am.example.com/#/alerts") == "https://am.example.com", "alertmanager UI page")

        let existing = Source(kind: .prometheus, url: "https://prom.example.com/")
        let suggestions = [Suggestion(source: Source(kind: .prometheus, url: "https://prom.example.com/api/v1/alerts")),
                           Suggestion(source: Source(kind: .prometheus, url: "https://other.example.com")),
                           Suggestion(source: Source(kind: .probes))]
        let kept = Suggestions.filter(suggestions, existing: [existing, Source(kind: .probes)])
        #expect(kept.count == 1 && kept[0].source.url == "https://other.example.com", "suggestions skip kinds and URLs already configured")
        #expect(Suggestion(source: Source(name: "Docker", kind: .probes), detail: "OrbStack").label == "Docker · OrbStack", "suggestion label")
        // Live detection isn't run here: it would ask gh and glab about the developer's own logins.
        #expect(IntegrationGroup.allCases.allSatisfy { !$0.kinds.isEmpty }, "every group has at least one kind")
    }

    @Test("#97: clearing a source drops its cached default branches") func defaultBranchCache() async throws {
        let cache = DefaultBranchCache()
        let source = Source(kind: .githubActions, url: "https://api.github.com", auth: .bearer)
        let other = Source(kind: .githubActions, url: "https://api.github.com", auth: .bearer)
        var fetches = 0
        func lookup(_ source: Source) async throws -> String {
            try await cache.branch(source: source, path: "owner/repo") { fetches += 1; return "main" }
        }
        _ = try await lookup(source)
        _ = try await lookup(source)
        _ = try await lookup(other)
        #expect(fetches == 2, "one fetch per source and repo")
        await cache.clear(source.id)
        _ = try await lookup(source)
        _ = try await lookup(other)
        #expect(fetches == 3, "only the cleared source fetches again")
    }

    @Test("Source capabilities follow their connector") func capabilities() {
        let kinds = SourceKind.allCases
        #expect(kinds.filter(\.canSilence) == [.grafana, .alertmanager])
        #expect(kinds.filter(\.usesTenant) == [.mimir, .alertmanager, .loki])
        #expect(kinds.filter(\.supportsPinnedQueries) == [.prometheus, .mimir])
        #expect(kinds.filter(\.supportsScrapeTargets) == [.prometheus])

        let mimir = SourceKind.mimir.integration.credentialEnvironment
        let loki = SourceKind.loki.integration.credentialEnvironment
        #expect(mimir.secret == "MIMIR_API_KEY" && mimir.user == "MIMIR_API_USER")
        #expect(loki.secret == "LOKI_PASSWORD" && loki.user == "LOKI_USERNAME")
        #expect(kinds.filter { $0.integration.credentialEnvironment.secret != nil } == [.mimir, .loki])
    }

    @Test("This Mac gauges and Check decoding") func gauges() throws {
        #expect(ThisMac.cpuCheck(18, settings: ThisMacSettings.defaultCPU).gauge == 0.18, "CPU gauge")
        #expect(ThisMac.diskCheck(available: 41, total: 100, settings: ThisMacSettings.defaultDisk).gauge == 0.41, "disk free gauge")
        #expect(ThisMac.batteryCheck(charge: 82, onBattery: true, charging: false, health: nil, settings: ThisMacSettings.defaultBattery).gauge == 0.82,
                "battery gauge")
        #expect(ThisMac.pressureCheck(1).gauge == nil && ThisMac.thermalCheck(.nominal).gauge == nil, "memory and thermal stay text")
        let old = Data(#"{"id":"c","name":"CPU","value":18,"display":"18 %","state":"ok"}"#.utf8)
        let check = try JSONDecoder().decode(Check.self, from: old)
        #expect(check.gauge == nil && check.resetsAt == nil && check.observedAt == nil && check.display == "18 %", "old Check JSON decodes")
    }

    @Test("This Mac checks and Shell") func thisMac() async throws {
        #expect(ThisMac.cpuPercent(previous: [100, 50, 800, 50], current: [200, 100, 950, 50]) == 50, "CPU busy share")
        let wrapped = ThisMac.cpuPercent(previous: [UInt32.max - 9, 0, 0, 0], current: [10, 0, 20, 0])
        #expect(wrapped.map { $0 > 0 && $0 <= 100 } == true, "counter wraparound gives no negative value")
        #expect(ThisMac.cpuPercent(previous: [1, 1, 1, 1], current: [1, 1, 1, 1]) == nil, "no ticks, no value")
        let cpu = ThisMacSettings.defaultCPU
        #expect(ThisMac.cpuCheck(85, settings: cpu).state == .ok && ThisMac.cpuCheck(85.1, settings: cpu).state == .warn
              && ThisMac.cpuCheck(96, settings: cpu).state == .crit && ThisMac.cpuCheck(96.4, settings: cpu).display == "96 %", "CPU thresholds")
        #expect(ThisMac.cpuCheck(nil, settings: cpu).state == .unknown, "CPU without a sample")

        #expect(ThisMac.pressureCheck(1).state == .ok && ThisMac.pressureCheck(2).state == .warn && ThisMac.pressureCheck(4).state == .crit
              && ThisMac.pressureCheck(3).state == .unknown && ThisMac.pressureCheck(nil).state == .unknown, "memory pressure levels")
        #expect(ThisMac.thermalCheck(.nominal).state == .ok && ThisMac.thermalCheck(.fair).state == .ok
              && ThisMac.thermalCheck(.serious).state == .warn && ThisMac.thermalCheck(.critical).state == .crit, "thermal states")

        let battery = ThisMacSettings.defaultBattery
        #expect(ThisMac.batteryCheck(charge: 9, onBattery: false, charging: true, health: "Good", settings: battery).state == .ok, "low charge on AC is fine")
        let low = ThisMac.batteryCheck(charge: 15, onBattery: true, charging: false, health: nil, settings: battery)
        #expect(low.state == .warn && low.display == "15 % · on battery", "low charge on battery warns")
        #expect(ThisMac.batteryCheck(charge: 9, onBattery: true, charging: false, health: nil, settings: battery).state == .crit, "very low charge")
        #expect(ThisMac.batteryCheck(charge: 100, onBattery: false, charging: false, health: nil, settings: battery).display == "100 % · on power", "on power")
        let poor = ThisMac.batteryCheck(charge: 81, onBattery: false, charging: true, health: "Poor", settings: battery)
        #expect(poor.state == .warn && poor.message == "Service recommended" && poor.display == "81 % · charging", "poor health warns")

        let disk = ThisMac.diskCheck(available: 212_000_000_000, total: 920_000_000_000, settings: ThisMacSettings.defaultDisk)
        #expect(disk.state == .ok && disk.display == "212 GB · 23 %", "disk display")
        #expect(ThisMac.diskCheck(available: 40, total: 1000, settings: ThisMacSettings.defaultDisk).state == .crit, "disk crit below 5 %")
        #expect(ThisMac.diskCheck(available: 0, total: 0, settings: ThisMacSettings.defaultDisk).state == .unknown, "disk without a size")

        let ps = """
         %CPU    RSS COMM
        180.0 3200000 Xcode
         45,2 512000 Google Chrome Helper
         30.0  20000 mds_stores
          1.0   1000 zsh
        """
        #expect(ThisMac.topProcesses(psOutput: ps, by: .cpu) == "Top: Xcode 180% · Google Chrome Helper 45% · mds_stores 30%", "top by CPU, names with spaces")
        #expect(ThisMac.topProcesses(psOutput: ps, by: .memory) == "Top: Xcode 3.3 GB · Google Chrome Helper 524 MB · mds_stores 20.5 MB", "top by memory")
        #expect(ThisMac.topProcesses(psOutput: " %CPU RSS COMM", by: .cpu) == nil, "no rows")

        let sparse = try Store.decoder.decode(Source.self, from: Data(#"{"kind":"thisMac","thisMac":{}}"#.utf8))
        #expect(sparse.thisMac == ThisMacSettings() && sparse.isComplete && sparse.displayName == "This Mac", "sparse This Mac settings")
        #expect(try Store.decoder.decode(Source.self, from: Data(#"{"url":"https://x"}"#.utf8)).thisMac == ThisMacSettings(), "older sources get defaults")
        var off = Source(kind: .thisMac)
        off.thisMac = ThisMacSettings(cpu: MetricSetting(false), memory: false, disk: MetricSetting(false), thermal: false, battery: MetricSetting(false))
        #expect(!off.isComplete, "all checks off is incomplete")

        let live = try await Fetcher.fetch(for: Source(kind: .thisMac), credentials: Credentials())
        let ids = live.checks.map(\.id)
        #expect(["mac.cpu", "mac.memory", "mac.disk", "mac.thermal"].allSatisfy(ids.contains), "live This Mac checks: \(ids)")
        #expect(!live.checks.contains { $0.state == .unknown }, "no unknown live checks: \(live.checks.map { "\($0.id) \($0.display)" })")

        let echo = try await Shell.run(["/bin/echo", "hi"], loginShell: false)
        #expect(echo == "hi", "shell runs a binary")
        do { _ = try await Shell.run(["/nonexistent/velto-tool"], loginShell: false); Issue.record("missing binary must fail") }
        catch { #expect(error as? FetchError == .notInstalled("velto-tool not found"), "missing binary is not installed: \(error)") }
        do { _ = try await Shell.run(["velto-missing-tool"], loginShell: true); Issue.record("missing command must fail") }
        catch { #expect(error as? FetchError == .notInstalled("velto-missing-tool not found"), "missing command in login shell: \(error)") }
        do { _ = try await Shell.run(["/bin/sh", "-c", "echo nope >&2; exit 3"], loginShell: false); Issue.record("exit 3 must fail") }
        catch { #expect(error as? FetchError == .unavailable("sh failed (exit 3): nope"), "non-zero exit: \(error)") }
        do { _ = try await Shell.run(["/bin/sleep", "5"], loginShell: false, timeout: 0.5); Issue.record("timeout must fail") }
        catch { #expect(error as? FetchError == .unavailable("sleep timed out after 0s"), "timeout: \(error)") }
        let big = try await Shell.run(["/bin/sh", "-c", "head -c 200000 /dev/zero | tr '\\0' a"], loginShell: false)
        #expect(big.count == 200_000, "large output does not block")
    }

    @Test("Statuspage") func statuspage() throws {
        let summary = Data("""
        {"page":{"id":"p"},"status":{"indicator":"major"},
         "components":[
           {"id":"c1","name":"Actions","status":"major_outage","group":false},
           {"id":"c2","name":"Pages","status":"partial_outage","group":false},
           {"id":"g1","name":"Europe","status":"major_outage","group":true},
           {"id":"c3","name":"API","status":"degraded_performance","group":false},
           {"id":"c4","name":"Git","status":"operational"},
           {"id":"c5","name":"Webhooks","status":"under_maintenance","group":false}],
         "incidents":[
           {"id":"i1","name":"Actions runs delayed","status":"investigating","impact":"major","created_at":"2027-01-15T07:00:00.123Z",
            "shortlink":"https://stspg.io/abc","incident_updates":[{"body":"We are investigating."},{"body":"older"}],
            "components":[{"id":"c1","name":"Actions"}]},
           {"id":"i2","name":"Old","status":"resolved","impact":"critical","components":[{"id":"c2","name":"Pages"}]}],
         "scheduled_maintenances":[{"id":"m1","name":"DB upgrade","status":"in_progress"}]}
        """.utf8)
        let alerts = try Statuspage.parse(summary)
        try #require(alerts.count == 2, "one incident and one uncovered component: \(alerts.map(\.name))")
        #expect(alerts[0].id == "sp:i1" && alerts[0].severity == .critical && alerts[0].severityLabel == "major", "major incident is critical")
        #expect(alerts[0].target == "Actions" && alerts[0].summary == "We are investigating." && alerts[0].url == "https://stspg.io/abc", "incident details")
        #expect(alerts[0].activeAt != nil, "incident start")
        #expect(alerts[1].id == "sp:c:c2" && alerts[1].name == "Pages · Partial outage" && alerts[1].severity == .warning, "uncovered partial outage warns")
        #expect(try Statuspage.parse(summary).map(\.id) == alerts.map(\.id), "ids stable")
        let minor = Data(#"{"components":[],"incidents":[{"id":"x","name":"Slow","status":"monitoring","impact":"minor"},{"id":"y","name":"Note","status":"identified","impact":"none"}]}"#.utf8)
        #expect(try Statuspage.parse(minor).map(\.severity) == [.warning, .info], "minor warns, none is info")
        do { _ = try Statuspage.parse(Data("<html>".utf8)); Issue.record("html must fail") } catch {}
        let noIncidents = Data(#"{"page":{},"status":{},"components":[{"id":"a","name":"Chat","status":"major_outage"}]}"#.utf8)
        #expect(try Statuspage.parse(noIncidents).map(\.severity) == [.critical], "incident.io pages without an incidents list")
        let cdn = Data(#"{"components":[{"id":"asia","name":"Asia","status":"partial_outage","group":true},{"id":"a1","name":"Tokyo","status":"partial_outage","group_id":"asia"},{"id":"a2","name":"Osaka","status":"major_outage","group_id":"asia"},{"id":"e","name":"Europe","status":"operational","group":true},{"id":"e1","name":"Paris","status":"partial_outage","group_id":"e"}],"incidents":[]}"#.utf8)
        let folded = try Statuspage.parse(cdn)
        #expect(folded.map(\.id) == ["sp:g:asia", "sp:g:e"] && folded[0].name == "Asia · 2 components in major outage" && folded[0].target == "Tokyo, Osaka"
              && folded[0].severity == .critical && folded[1].name == "Paris · Partial outage", "grouped components fold into one alert: \(folded.map(\.name))")

        #expect(Source(kind: .statuspage, url: "https://www.githubstatus.com/").alertsURL()?.absoluteString == "https://www.githubstatus.com/api/v2/summary.json", "endpoint, trailing slash")
        #expect(Source(kind: .statuspage, url: "https://www.githubstatus.com").alertsURL()?.absoluteString == "https://www.githubstatus.com/api/v2/summary.json", "endpoint")
        let sp = SourceKind.statuspage.integration
        #expect(sp.normalize("https://www.githubstatus.com/incidents/abc123") == "https://www.githubstatus.com", "incident link")
        #expect(sp.normalize("https://www.githubstatus.com/api/v2/summary.json") == "https://www.githubstatus.com", "summary.json link")
        #expect(sp.normalize("status.openai.com") == "https://status.openai.com", "bare host")
        #expect(SourceKind.statuspage.authMethods.isEmpty && SourceKind.statuspage.group == .uptime, "no auth, uptime group")
        #expect(Statuspage.presets.count == 10 && Statuspage.presets.allSatisfy { sp.normalize($0.url) == $0.url }, "presets are clean base URLs")
    }

    @Test("#70: help texts point at what's really missing") func helpTexts() throws {
        let github = SourceKind.githubActions.integration
        #expect(github.normalize("ghe.example.com/api/v3") == "https://ghe.example.com/api/v3", "a bare Enterprise host gets https://")
        #expect(github.normalize("github.com") == "https://api.github.com")
        #expect(github.normalize("") == "")

        let keyHelp = try #require(SourceKind.healthchecks.integration.keyHelp(for: Source(kind: .healthchecks, url: "https://hc.example.com")))
        #expect(keyHelp.url.absoluteString == "https://hc.example.com", "no /projects/ route exists")

        let badURL = Source(kind: .githubActions, url: "ftp://ghe.example.com", repos: ["o/r"])
        #expect(!badURL.isComplete && badURL.incompleteHint == "Needs a URL")
        #expect(Source(kind: .githubActions, url: "https://api.github.com").incompleteHint == "Needs a repository")
        #expect(Source(kind: .gitlab, url: "ftp://gitlab.example.com", repos: ["g/p"]).incompleteHint == "Needs a URL")
        #expect(Source(kind: .probes).incompleteHint == "Needs a probe")
    }

    @Test("Uptime Kuma, Gatus, Healthchecks") func uptime() throws {
        let kuma = #"""
        # HELP monitor_status Monitor Status (1 = UP, 0= DOWN, 2= PENDING, 3= MAINTENANCE)
        # TYPE monitor_status gauge
        monitor_status{monitor_name="Web",monitor_type="http",monitor_url="https://example.com",monitor_hostname="null",monitor_port="null"} 1
        monitor_status{monitor_id="7",monitor_name="DB \"main\", eu",monitor_type="port",monitor_url="https://",monitor_hostname="db.lan",monitor_port="5432"} 0
        monitor_status{monitor_name="Queue",monitor_type="http",monitor_url="https://q.example.com",monitor_hostname="null",monitor_port="null"} 2
        monitor_status{monitor_name="Backup",monitor_type="http",monitor_url="null",monitor_hostname="null",monitor_port="null"} 3
        monitor_status{monitor_name="All",monitor_type="group",monitor_url="null",monitor_hostname="null",monitor_port="null"} 0
        monitor_response_time{monitor_name="Web",monitor_type="http"} 120
        """#
        let kumaAlerts = try UptimeKuma.parse(kuma)
        try #require(kumaAlerts.count == 2, "down and pending only: \(kumaAlerts.map(\.name))")
        #expect(kumaAlerts[0].name == "DB \"main\", eu" && kumaAlerts[0].severity == .critical && kumaAlerts[0].id == "kuma:7"
              && kumaAlerts[0].target == "db.lan" && kumaAlerts[0].summary == "Down", "down monitor with escaped name")
        #expect(kumaAlerts[1].name == "Queue" && kumaAlerts[1].severity == .warning && kumaAlerts[1].target == "https://q.example.com", "pending monitor")
        do { _ = try UptimeKuma.parse("<html>login</html>"); Issue.record("no monitor_status must fail") }
        catch { #expect(error as? FetchError == .unexpectedResponse, "no monitor_status is unexpected") }
        var kumaSource = Source(kind: .uptimeKuma, url: "https://kuma.example.com", auth: .apiKey)
        #expect(kumaSource.alertsURL()?.absoluteString == "https://kuma.example.com/metrics", "kuma endpoint")
        #expect(kumaSource.request(credentials: Credentials(token: "key"))?.value(forHTTPHeaderField: "Authorization") == "Basic OmtleQ==", "kuma API key as basic auth")
        #expect(SourceKind.uptimeKuma.integration.keyHelp(for: kumaSource)?.url.absoluteString == "https://kuma.example.com/settings/api-keys", "kuma key link")
        kumaSource.auth = .none
        #expect(kumaSource.request(credentials: Credentials(token: "key"))?.value(forHTTPHeaderField: "Authorization") == nil, "no header without apiKey auth")

        let gatus = Data("""
        [{"name":"web","group":"core","key":"core_web","results":[{"success":true,"timestamp":"2027-01-15T07:00:00Z"}]},
         {"name":"api","group":"","key":"_api","results":[
            {"success":true,"timestamp":"2027-01-15T06:59:00Z"},
            {"success":false,"timestamp":"2027-01-15T07:00:00.123456789Z","errors":["dial tcp: connection refused"],"conditionResults":[{"condition":"[CONNECTED] == true","success":false}]}]},
         {"name":"blog","group":"core","key":"core_blog","results":[
            {"success":false,"timestamp":"2027-01-15T07:00:00Z","conditionResults":[{"condition":"[STATUS] == 200","success":true},{"condition":"[BODY].id == 43","success":false}]}]},
         {"name":"empty","key":"x"}]
        """.utf8)
        let gatusAlerts = try Gatus.parse(gatus, base: "https://status.example.com")
        #expect(gatusAlerts.count == 2, "two failing endpoints")
        let api = try #require(gatusAlerts.first { $0.name == "api" })
        #expect(api.id == "gatus:_api" && api.target == nil && api.summary == "dial tcp: connection refused" && api.url == "https://status.example.com/endpoints/_api"
              && api.severity == .critical, "error summary, empty group dropped")
        #expect(gatusAlerts.first { $0.name == "blog" }?.summary == "[BODY].id == 43" && gatusAlerts.first { $0.name == "blog" }?.target == "core", "failed condition summary")
        #expect(Source(kind: .gatus, url: "https://status.example.com/").alertsURL()?.absoluteString == "https://status.example.com/api/v1/endpoints/statuses?page=1&pageSize=1", "gatus endpoint")
        #expect(SourceKind.gatus.authMethods == [.none, .basic], "gatus auth")

        let hc = Data("""
        {"checks":[
          {"name":"New","status":"new","last_ping":null,"next_ping":null,"unique_key":"a1"},
          {"name":"Up","status":"up","last_ping":"2027-01-15T07:00:00+00:00","unique_key":"a2"},
          {"name":"Backup","tags":"prod db","status":"grace","last_ping":"2027-01-15T06:00:00+00:00","next_ping":"2027-01-15T07:00:00+00:00","unique_key":"a3"},
          {"name":"Cron","tags":"","status":"down","last_ping":null,"next_ping":null,"unique_key":"a4"},
          {"name":"Paused","status":"paused","unique_key":"a5"}]}
        """.utf8)
        let checkedAt = try #require(AlertParser.parseDate("2027-01-17T06:00:00Z"))
        let hcAlerts = try Healthchecks.parse(hc, now: checkedAt)
        try #require(hcAlerts.map(\.id) == ["hc:a4", "hc:a3"], "down first, then grace: \(hcAlerts.map(\.id))")
        #expect(hcAlerts[0].summary == "Never pinged" && hcAlerts[0].target == nil && hcAlerts[0].severity == .critical, "never pinged")
        #expect(hcAlerts[1].summary == "Last ping 2d ago" && hcAlerts[1].target == "prod db" && hcAlerts[1].activeAt != nil, "late check")
        var hcSource = Source(kind: .healthchecks, url: "https://healthchecks.io", auth: .apiKey)
        #expect(hcSource.request(credentials: Credentials(token: "k"))?.value(forHTTPHeaderField: "X-Api-Key") == "k"
              && hcSource.request(credentials: Credentials(token: "k"))?.value(forHTTPHeaderField: "Authorization") == nil, "X-Api-Key header")
        #expect(hcSource.alertsURL()?.absoluteString == "https://healthchecks.io/api/v3/checks/" && SourceKind.healthchecks.defaultURL == "https://healthchecks.io", "healthchecks endpoint and default")
        hcSource.url = "https://hc.lan"
        #expect(SourceKind.healthchecks.integration.keyHelp(for: hcSource)?.url.absoluteString == "https://hc.lan", "self-hosted key link (#70)")

        let roundTrip = try Store.decoder.decode(Source.self, from: Store.encoder.encode(hcSource))
        #expect(roundTrip.auth == .apiKey, "apiKey round-trips")
        #expect(try Store.decoder.decode(Source.self, from: Data(#"{"url":"https://x","auth":"bearer"}"#.utf8)).auth == .bearer, "v0.4 bearer config loads")

        let k = SourceKind.uptimeKuma.integration, g = SourceKind.gatus.integration, h = SourceKind.healthchecks.integration
        #expect(k.normalize("https://kuma.example.com/dashboard/12") == "https://kuma.example.com", "kuma dashboard link")
        #expect(k.normalize("https://kuma.example.com/metrics") == "https://kuma.example.com" && k.normalize("kuma.lan:3001/status/home") == "https://kuma.lan:3001", "kuma metrics and status page")
        #expect(g.normalize("https://status.example.com/endpoints/core_web") == "https://status.example.com" && g.normalize("https://status.example.com/api/v1/endpoints/statuses") == "https://status.example.com", "gatus links")
        #expect(h.normalize("https://healthchecks.io/projects/abc/checks/") == "https://healthchecks.io" && h.normalize("hc.lan/api/v3/checks/") == "https://hc.lan", "healthchecks links")
    }

    @Test("PagerDuty") func pagerDuty() throws {
        let incidents = Data("""
        {"incidents":[
          {"id":"P1","incident_number":101,"title":"DB down","status":"triggered","urgency":"high","created_at":"2027-01-15T07:00:00Z","html_url":"https://acme.pagerduty.com/incidents/P1","service":{"summary":"Postgres"}},
          {"id":"P2","incident_number":102,"title":"Slow API","status":"triggered","urgency":"low","created_at":"2027-01-15T07:10:00Z","html_url":"https://acme.pagerduty.com/incidents/P2","service":{"summary":"API"}},
          {"id":"P3","incident_number":103,"title":"Disk","status":"acknowledged","urgency":"high","created_at":"2027-01-15T06:00:00Z","html_url":"https://acme.pagerduty.com/incidents/P3","service":{"summary":"Storage"}}],
         "limit":100,"offset":0,"more":false}
        """.utf8)
        let alerts = try PagerDuty.result(incidents).alerts
        try #require(alerts.map(\.severity) == [.critical, .warning, .info], "PagerDuty severities: \(alerts.map(\.severity))")
        #expect(alerts[0].id == "pd:P1" && alerts[0].target == "Postgres" && alerts[0].summary == "#101" && alerts[0].url == "https://acme.pagerduty.com/incidents/P1", "PagerDuty details")
        #expect(alerts[2].severityLabel == "acknowledged", "acknowledged label")
        let pd = Source(kind: .pagerduty, url: "https://api.pagerduty.com", auth: .apiKey)
        let request = try #require(pd.request(credentials: Credentials(token: "k")))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Token token=k" && request.value(forHTTPHeaderField: "Accept") == "application/vnd.pagerduty+json;version=2", "PagerDuty headers")
        #expect(request.url?.absoluteString.contains("statuses%5B%5D=triggered&statuses%5B%5D=acknowledged") == true, "statuses[] encoded")
        #expect(request.url?.query?.contains("date_range=all") == true, "#9: include older incidents")
        #expect(SourceKind.pagerduty.group == .incidents && SourceKind.pagerduty.defaultURL == "https://api.pagerduty.com", "PagerDuty group and default URL")
        let n = SourceKind.pagerduty.integration
        #expect(n.normalize("https://acme.pagerduty.com/incidents") == "https://api.pagerduty.com" && n.normalize("acme.eu.pagerduty.com") == "https://api.eu.pagerduty.com", "PagerDuty web URLs map to the API")
        #expect(prod.request(credentials: Credentials())?.value(forHTTPHeaderField: "Accept") == "application/json", "other kinds keep the JSON Accept")
    }

    @Test("Docker") func docker() async {
        func line(_ id: String, _ state: String, _ status: String, labels: String = "") -> String {
            #"{"ID":"\#(id)","Names":"\#(id)-name","Image":"img:\#(id)","State":"\#(state)","Status":"\#(status)","Labels":"\#(labels)"}"#
        }
        let output = [
            line("healthy", "running", "Up 2 hours (healthy)"),
            line("sick", "running", "Up 5 minutes (unhealthy)", labels: "com.docker.compose.project=shop,com.docker.compose.service=api"),
            line("loop", "restarting", "Restarting (1) 3 seconds ago"),
            line("dead", "dead", "Dead"),
            line("done", "exited", "Exited (0) 2 hours ago", labels: "com.docker.compose.project=shop"),
            line("oom", "exited", "Exited (137) 4 minutes ago", labels: "com.docker.compose.project=shop,path=/a,b"),
            line("killed", "exited", "Exited (137) 2 weeks ago", labels: "com.docker.compose.project=shop"),
            line("stopped", "exited", "Exited (143) 2 weeks ago", labels: "com.docker.compose.project=shop"),
            line("crash", "exited", "Exited (139) 1 minute ago", labels: "com.docker.compose.project=shop"),
            line("oneoff", "exited", "Exited (1) 1 hour ago"),
            line("always", "exited", "Exited (1) 1 minute ago"),
            line("bare", "created", "Created"),
            "not json",
        ].joined(separator: "\n")
        let containers = Docker.parse(output)
        #expect(containers.count == 12, "twelve containers parsed")
        #expect(containers.first { $0.id == "oom" }?.labels == ["com.docker.compose.project": "shop", "path": "/a,b"], "label values with commas")
        #expect(containers.first { $0.id == "bare" }?.labels.isEmpty == true, "empty labels")
        #expect(Docker.exitCode("Exited (137) 4 minutes ago") == 137 && Docker.exitCode("Exited (0) 2 hours ago") == 0 && Docker.exitCode("Up 2 hours") == nil, "exit codes")
        // Real IDs are hex; needsInspect drops anything else (#17).
        func hex(_ word: String) -> String { word.utf8.map { String(format: "%02x", $0) }.joined().padding(toLength: 12, withPad: "0", startingAt: 0) }
        let hexed = containers.map { var c = $0; c.id = hex(c.id); return c }
        #expect(Docker.needsInspect(hexed) == ["oom", "killed", "oneoff", "always"].map(hex), "inspect unlabelled exits and 137s: \(Docker.needsInspect(hexed))")
        let inspected = Docker.parseInspect("oom true \nkilled false \noneoff false no\nalways false always\n")
        #expect(inspected["always"] == Docker.Inspection(oomKilled: false, restartPolicy: "always") && inspected["oom"]?.oomKilled == true && inspected["oom"]?.restartPolicy == "", "inspect lines")
        let alerts = Docker.alerts(containers, inspected: inspected)
        #expect(Set(alerts.map(\.id)) == ["docker:sick", "docker:loop", "docker:dead", "docker:oom", "docker:crash", "docker:always"], "docker alert set: \(alerts.map(\.id))")
        #expect(alerts.first { $0.id == "docker:oom" }?.summary == "Exited (137) 4 minutes ago · out of memory", "OOM summary")
        let sick = alerts.first { $0.id == "docker:sick" }
        #expect(sick?.severity == .critical && sick?.name == "sick-name" && sick?.target == "img:sick" && sick?.summary == "Up 5 minutes (unhealthy)"
              && sick?.labels == ["compose_project": "shop", "compose_service": "api"], "alert details and compose labels")
        let unknown = Docker.alerts(containers, inspected: [:])
        #expect(!unknown.contains { $0.id == "docker:always" || $0.id == "docker:oom" }, "unknown policy or OOM state stays quiet")

        #expect(Docker.validContext("") && Docker.validContext("orbstack") && Docker.validContext("desktop-linux") && !Docker.validContext("a;rm -rf"), "context validation")
        #expect(!Source(kind: .docker, dockerContext: "a;rm -rf").isComplete && Source(kind: .docker).isComplete, "unsafe context is incomplete")
        #expect(try! Store.decoder.decode(Source.self, from: Data(#"{"kind":"docker"}"#.utf8)).dockerContext == "", "sparse docker source")
        #expect(Docker.executable { $0 == "/usr/local/bin/docker" || $0 == "/Applications/Docker.app/Contents/Resources/bin/docker" } == "/usr/local/bin/docker", "first existing docker wins")
        #expect(Docker.executable { _ in false } == nil, "no docker found")
        #expect(SourceKind.docker.group == .local && !SourceKind.docker.needsURL && SourceKind.docker.authMethods.isEmpty && !SourceKind.docker.checksOnly, "docker kind")

        do {
            let live = try await Fetcher.fetch(for: Source(kind: .docker), credentials: Credentials())
            FileHandle.standardError.write(Data("docker: \(live.alerts.count) alerts\n".utf8))
        } catch let error as FetchError {
            #expect(error == .unavailable("Docker isn't running") || error == .notInstalled("docker not found · install Docker or OrbStack"), "docker error is named: \(error)")
        } catch {
            Issue.record("unexpected docker error \(error)")
        }
    }

    @Test("GitHub Actions and GitLab") func ci() throws {
        #expect(CIRepo.parse("a/b")! == ("a/b", nil) && CIRepo.parse("a/b@release")! == ("a/b", "release"), "repo and branch")
        #expect(CIRepo.parse("group/sub/proj@feat@x")! == ("group/sub/proj@feat", "x"), "splits on the last @")
        #expect(CIRepo.parse("nobranch") == nil && CIRepo.parse("") == nil && CIRepo.parse("@main") == nil, "invalid repos")
        #expect(CIRepo.parse(" a/b@ ")! == ("a/b", nil), "empty branch is the default branch")

        let normalized: [(String, String?)] = [
            ("https://github.com/o/r", "o/r"), ("https://github.com/o/r.git", "o/r"), ("git@github.com:o/r.git", "o/r"),
            ("https://github.com/o/r/actions/workflows/ci.yml", "o/r"), ("https://gitlab.com/g/sub/p/-/pipelines", "g/sub/p"),
            ("o/r@release", "o/r@release"), ("https://github.com/o/r@main", "o/r@main"), ("git@gitlab.com:g/sub/p.git@dev", "g/sub/p@dev"),
            ("https://example.com", nil), ("just text", nil),
        ]
        for (input, expected) in normalized { #expect(CIRepo.normalize(input) == expected, "normalize \(input) → \(CIRepo.normalize(input) ?? "nil")") }
        #expect(GitLab.projectID("group/sub/proj") == "group%2Fsub%2Fproj" && CIRepo.encode("feature/x") == "feature%2Fx", "path encoding")

        let runs = Data("""
        {"total_count":4,"workflow_runs":[
          {"name":"CI","workflow_id":1,"conclusion":"failure","created_at":"2027-01-15T07:00:00Z","updated_at":"2027-01-15T07:05:00Z","html_url":"https://github.com/o/r/actions/runs/4","head_commit":{"message":"Fix login\\n\\nlong body"},"actor":{"login":"mfox"}},
          {"name":"CI","workflow_id":1,"conclusion":"success","created_at":"2027-01-15T06:00:00Z","updated_at":"2027-01-15T06:05:00Z","html_url":"https://github.com/o/r/actions/runs/3"},
          {"name":"Release","workflow_id":2,"conclusion":"cancelled","created_at":"2027-01-15T07:10:00Z","updated_at":"2027-01-15T07:11:00Z","html_url":"https://github.com/o/r/actions/runs/6"},
          {"name":"Release","workflow_id":2,"conclusion":"timed_out","created_at":"2027-01-15T05:00:00Z","updated_at":"2027-01-15T05:30:00Z","html_url":"https://github.com/o/r/actions/runs/2"}]}
        """.utf8)
        let gh = try GitHubActions.alerts(runsJSON: runs, repo: "o/r", branch: "main")
        try #require(gh.map(\.id) == ["gh:o/r@main:1", "gh:o/r@main:2"], "newest decisive run per workflow: \(gh.map(\.id))")
        #expect(gh[0].name == "CI" && gh[0].target == "o/r@main" && gh[0].summary == "Fix login · mfox" && gh[0].url == "https://github.com/o/r/actions/runs/4"
              && gh[0].severity == .critical && gh[0].activeAt != nil, "GitHub alert details")
        #expect(gh[1].url == "https://github.com/o/r/actions/runs/2", "cancelled run skipped for the previous one")
        let green = Data(#"{"workflow_runs":[{"name":"CI","workflow_id":1,"conclusion":"success","created_at":"2027-01-15T08:00:00Z"},{"name":"CI","workflow_id":1,"conclusion":"failure","created_at":"2027-01-15T07:00:00Z"}]}"#.utf8)
        #expect(try GitHubActions.alerts(runsJSON: green, repo: "o/r", branch: "main").isEmpty, "fixed build resolves")
        #expect(try GitHubActions.defaultBranch(Data(#"{"default_branch":"trunk"}"#.utf8)) == "trunk", "GitHub default branch")

        let pipelines = Data("""
        [{"id":30,"iid":12,"status":"canceled","source":"push","updated_at":"2027-01-15T07:10:00Z","web_url":"https://gitlab.com/g/p/-/pipelines/30"},
         {"id":29,"iid":11,"status":"failed","source":"schedule","updated_at":"2027-01-15T07:00:00Z","web_url":"https://gitlab.com/g/p/-/pipelines/29"},
         {"id":28,"iid":10,"status":"success","source":"push"}]
        """.utf8)
        let gl = try GitLab.alerts(pipelinesJSON: pipelines, repo: "g/p", branch: "main")
        #expect(gl.count == 1 && gl[0].id == "gl:g/p@main" && gl[0].name == "Pipeline failed" && gl[0].summary == "#11 · schedule"
              && gl[0].url == "https://gitlab.com/g/p/-/pipelines/29" && gl[0].target == "g/p@main", "GitLab: canceled skipped, failed fires")
        #expect(try GitLab.alerts(pipelinesJSON: Data("[]".utf8), repo: "g/p", branch: "main").isEmpty, "no pipelines")

        let ghRepos = try GitHubActions.repositories(Data(#"[{"full_name":"o/new","pushed_at":"2027-01-15T07:00:00Z"},{"full_name":"o/old","pushed_at":null}]"#.utf8))
        #expect(ghRepos.map(\.path) == ["o/new", "o/old"] && ghRepos[0].activity != nil, "GitHub repo list")
        let glRepos = try GitLab.repositories(Data(#"[{"path_with_namespace":"g/sub/p","last_activity_at":"2027-01-15T07:00:00.123Z"}]"#.utf8))
        #expect(glRepos.map(\.path) == ["g/sub/p"] && glRepos[0].activity != nil, "GitLab project list")

        let github = Source(kind: .githubActions, url: "https://api.github.com", auth: .bearer, repos: ["o/r"])
        let ghRequest = github.request(for: URL(string: "https://api.github.com/repos/o/r")!, credentials: Credentials(token: "t"))
        #expect(ghRequest.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json" && ghRequest.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28"
              && ghRequest.value(forHTTPHeaderField: "Authorization") == "Bearer t", "GitHub headers")
        let gitlab = Source(kind: .gitlab, url: "https://gitlab.com", auth: .apiKey, repos: ["g/p"])
        #expect(gitlab.request(for: URL(string: "https://gitlab.com/api/v4/projects/x")!, credentials: Credentials(token: "k")).value(forHTTPHeaderField: "PRIVATE-TOKEN") == "k", "GitLab PRIVATE-TOKEN")
        #expect(github.isComplete && !Source(kind: .githubActions, url: "https://api.github.com").isComplete
              && !Source(kind: .githubActions, url: "https://api.github.com", repos: ["nope"]).isComplete, "CI needs a parseable repo")
        #expect(SourceKind.githubActions.authMethods == [.bearer, .command] && SourceKind.gitlab.authMethods == [.apiKey, .bearer, .command], "CI auth methods")
        #expect(SourceKind.githubActions.integration.normalize("https://github.com/") == "https://api.github.com"
              && SourceKind.githubActions.integration.normalize("https://ghe.acme.com/api/v3/") == "https://ghe.acme.com/api/v3", "GitHub URL normalize")
        #expect(SourceKind.gitlab.integration.normalize("https://gitlab.com/g/p/-/pipelines") == "https://gitlab.com"
              && SourceKind.gitlab.integration.normalize("https://git.acme.com/api/v4/") == "https://git.acme.com", "GitLab URL normalize")
        #expect(GitHubActions.login(fromStatus: "github.com\n  ✓ Logged in to github.com account octocat (keyring)\n") == "octocat"
              && GitHubActions.login(fromStatus: "✓ Logged in to github.com as octo-cat (oauth_token)") == "octo-cat"
              && GitHubActions.login(fromStatus: "not logged in") == nil, "gh login from status")
        #expect(try Store.decoder.decode(Source.self, from: Data(#"{"url":"https://prom.example.com","kind":"prometheus"}"#.utf8)).repos.isEmpty, "v0.4 source without repos")
    }
}

extension IntegrationTests {
    @Test("#118: branch-specific CI results stay distinct and identical alerts are deduplicated")
    func ciBranchIdentity() async throws {
        let runs = Data(#"{"workflow_runs":[{"workflow_id":1,"conclusion":"failure"}]}"#.utf8)
        let pipelines = Data(#"[{"id":1,"status":"failed"}]"#.utf8)
        let source = Source(kind: .githubActions, repos: ["o/r", "o/r@release"])
        let github = try await CI.collect(source) { repo, branch in
            try GitHubActions.alerts(runsJSON: runs, repo: repo, branch: branch ?? "main")
        }
        let gitlab = try await CI.collect(source) { repo, branch in
            try GitLab.alerts(pipelinesJSON: pipelines, repo: repo, branch: branch ?? "main")
        }
        let expected: Set<String> = ["gh:o/r@main:1", "gh:o/r@release:1", "gl:o/r@main", "gl:o/r@release"]
        let alerts = github.alerts + gitlab.alerts
        #expect(Set(alerts.map(\.id)) == expected)
        let merged = SnapshotMerge.merge(previous: ok(source, []), result: .success(alerts + alerts), now: now)
        #expect(Set(merged.source.alerts.map(\.id)) == expected)
        #expect(merged.started.count == expected.count)

        let unknown = try await CI.collect(source) { _, branch in
            throw FetchError.http(branch == nil ? 403 : 404)
        }
        #expect(unknown.checks.map(\.id) == ["ci:o/r", "ci:o/r@release"])
    }

    @Test("#3: uniform CI errors go offline and partial failures stay visible")
    func ciFailures() async throws {
        let source = Source(kind: .githubActions, repos: ["o/a", "o/b"])
        for error in [FetchError.http(403), .http(404), .http(429), .http(503)] {
            await #expect(throws: error) {
                try await CI.collect(source) { _, _ in throw error }
            }
        }
        let first = now.addingTimeInterval(60)
        let second = now.addingTimeInterval(120)
        await #expect(throws: FetchError.rateLimited(until: second)) {
            try await CI.collect(source) { repo, _ in
                throw FetchError.rateLimited(until: repo == "o/a" ? first : second)
            }
        }
        let partial = try await CI.collect(source) { repo, _ in
            if repo == "o/a" { throw FetchError.rateLimited(until: second) }
            return [Alert(id: "b", name: "Build failed", severity: .critical)]
        }
        #expect(partial.alerts.map(\.id) == ["b"])
        #expect(partial.checks.count == 1 && partial.checks.first?.state == .unknown)
        #expect(partial.checks.first?.message?.contains("Rate limited") == true)
        #expect(partial.retryUntil == second)
    }

    @Test("#115: a missing pinned branch stays unknown even when it is the only one watched")
    func ciPinnedBranches() async throws {
        let gh = Source(kind: .githubActions, url: "https://api.github.com", repos: ["o/r@release/stable"])
        let missing = try await GitHubActions().fetch(gh) { url in
            #expect(url == "https://api.github.com/repos/o/r/branches/release%2Fstable")
            throw FetchError.http(404)
        }
        #expect(missing.checks.count == 1)
        #expect(missing.checks.first?.state == .unknown)
        #expect(missing.checks.first?.message?.contains("Branch not found: release/stable") == true)
        #expect(missing.alerts.isEmpty)

        let gl = Source(kind: .gitlab, url: "https://gitlab.com", repos: ["g/sub/project@release/stable"])
        let branch = "https://gitlab.com/api/v4/projects/g%2Fsub%2Fproject/repository/branches/release%2Fstable"
        let pipelines = "https://gitlab.com/api/v4/projects/g%2Fsub%2Fproject/pipelines?ref=release%2Fstable&scope=finished&per_page=20"
        let existing = try await GitLab().fetch(gl) { url in
            if url == branch { return Data("{}".utf8) }
            #expect(url == pipelines)
            return Data("[]".utf8)
        }
        #expect(existing.alerts.isEmpty && existing.checks.isEmpty)
        let cached = try await GitLab().fetch(gl) { url in
            #expect(url == pipelines)
            return Data("[]".utf8)
        }
        #expect(cached.alerts.isEmpty && cached.checks.isEmpty)
    }

    @Test("#10: a nightly workflow still reports a failure beyond 50 newer runs")
    func githubNightly() async throws {
        let prefix = "https://api.github.com/repos/o/r/actions/"
        let source = Source(kind: .githubActions, url: "https://api.github.com", repos: ["o/r"])
        let result = try await GitHubActions().fetch(source) { url in
            switch url {
            case "https://api.github.com/repos/o/r":
                return Data(#"{"default_branch":"main"}"#.utf8)
            case prefix + "workflows?per_page=100&page=1":
                return Data(#"{"total_count":2,"workflows":[{"id":1},{"id":2}]}"#.utf8)
            case prefix + "runs?branch=main&status=completed&exclude_pull_requests=true&per_page=50":
                let run = #"{"name":"Build","workflow_id":1,"conclusion":"success"}"#
                return Data("{\"workflow_runs\":[\(Array(repeating: run, count: 50).joined(separator: ","))]}".utf8)
            case let url where url.hasPrefix(prefix + "workflows/1/runs?"):
                return Data(#"{"workflow_runs":[{"name":"Build","workflow_id":1,"conclusion":"success"}]}"#.utf8)
            case let url where url.hasPrefix(prefix + "workflows/2/runs?"):
                #expect(url.contains("branch=main") && url.contains("status=completed") && url.contains("per_page=5"))
                return Data(#"{"workflow_runs":[{"name":"Nightly","workflow_id":2,"conclusion":"failure"}]}"#.utf8)
            default:
                Issue.record("Unexpected request: \(url)")
                throw FetchError.unexpectedResponse
            }
        }
        #expect(result.alerts.map(\.name) == ["Nightly"])
    }

    @Test("#11: fork runs, pull requests, and nondecisive conclusions cannot clear a branch failure")
    func githubBranchRuns() throws {
        let runs = Data("""
        {"workflow_runs":[
          {"workflow_id":1,"conclusion":"success","created_at":"2027-01-15T07:05:00Z","event":"pull_request","head_repository":{"full_name":"fork/r"}},
          {"workflow_id":1,"conclusion":"success","created_at":"2027-01-15T07:04:00Z","event":"pull_request_target","head_repository":{"full_name":"o/r"}},
          {"workflow_id":1,"conclusion":"success","created_at":"2027-01-15T07:03:00Z","event":"push","head_repository":{"full_name":"fork/r"}},
          {"workflow_id":1,"conclusion":"action_required","created_at":"2027-01-15T07:02:00Z"},
          {"workflow_id":1,"conclusion":"stale","created_at":"2027-01-15T07:01:00Z"},
          {"workflow_id":1,"conclusion":"failure","created_at":"2027-01-15T07:00:00Z","event":"push","head_repository":{"full_name":"O/R"}}]}
        """.utf8)
        #expect(try GitHubActions.alerts(runsJSON: runs, repo: "o/r", branch: "main").map(\.id) == ["gh:o/r@main:1"])
    }

    @Test("#102: cached branches refresh after one hour")
    func ciBranchCache() async throws {
        let cache = DefaultBranchCache()
        let source = Source(kind: .githubActions)
        #expect(try await cache.branch(source: source, path: "o/r", now: now) { "old" } == "old")
        #expect(try await cache.branch(source: source, path: "o/r", now: now.addingTimeInterval(3599)) { "new" } == "old")
        #expect(try await cache.branch(source: source, path: "o/r", now: now.addingTimeInterval(3600)) { "new" } == "new")
    }

    @Test("#111: a truncated PagerDuty response retains cached incidents")
    func pagerDutyIncomplete() throws {
        let source = Source(kind: .pagerduty)
        let cached = Alert(id: "pd:older", name: "Older incident", severity: .critical)
        let sample = Data(#"{"more":true,"incidents":[{"id":"recent","status":"triggered"}]}"#.utf8)
        let incomplete = try PagerDuty.result(sample)
        #expect(incomplete.checks.first?.state == .unknown)
        #expect(incomplete.checks.first?.message == "More than 100 open incidents")
        let merge = SnapshotMerge.merge(previous: ok(source, [cached]), result: .success(incomplete), now: now)
        #expect(merge.source.alerts.map(\.id) == ["pd:recent", "pd:older"])
        #expect(merge.ended.isEmpty && merge.source.resolved.isEmpty)

        let complete = try PagerDuty.result(Data(#"{"more":false,"incidents":[]}"#.utf8))
        let resolved = SnapshotMerge.merge(previous: merge.source, result: .success(complete), now: now)
        #expect(resolved.ended.map(\.id) == ["pd:recent", "pd:older"])
    }

    @Test("ServiceNow incidents and SLAs") func serviceNow() throws {
        let base = "https://acme.service-now.com"
        let incidents = Data("""
        {"result":[
          {"sys_id":"a1","number":"INC0010001","short_description":"Mail down","priority":"1 - Critical","assignment_group":"Service Desk","opened_at":"2027-01-15 07:00:00"},
          {"sys_id":"a2","number":"INC0010002","short_description":"VPN slow","priority":"3","assigned_to":"Robin Reader"},
          {"sys_id":"a3","number":"INC0010003","short_description":"Question","priority":{"value":"5","display_value":"5 - Planning"}},
          {"sys_id":"a4","number":"INC0010004","short_description":"Printer","priority":"2 - High"}]}
        """.utf8)
        let slas = Data("""
        {"result":[
          {"sys_id":"s1","sla":"Resolution P1","task":"INC0010001","has_breached":"true","business_percentage":"120.5"},
          {"sys_id":"s2","sla":"Response P3","task":{"value":"a2","display_value":"INC0010002"},"has_breached":false,"business_percentage":80},
          {"sys_id":"s3","sla":"Resolution P5","task":"INC0010003","has_breached":"false","business_percentage":"10.0"}]}
        """.utf8)
        let result = try ServiceNow.result(incidents: incidents, slas: .success(slas), base: base)
        let byID = Dictionary(uniqueKeysWithValues: result.alerts.map { ($0.id, $0) })
        #expect(byID["snow:a1"]?.severity == .critical && byID["snow:a4"]?.severity == .critical
                && byID["snow:a2"]?.severity == .warning && byID["snow:a3"]?.severity == .info, "priority labels, raw values and objects")
        let mail = try #require(byID["snow:a1"])
        #expect(mail.name == "Mail down" && mail.summary == "INC0010001" && mail.target == "Service Desk" && mail.severityLabel == "1 - Critical"
                && mail.url == base + "/nav_to.do?uri=incident.do?sys_id=a1" && mail.activeAt != nil, "incident details")
        #expect(byID["snow:a2"]?.target == "Robin Reader", "assignee when there is no group")
        #expect(byID["snow:sla:s1"]?.severity == .critical && byID["snow:sla:s1"]?.name == "SLA breached: Resolution P1 on INC0010001", "breached SLA")
        #expect(byID["snow:sla:s2"]?.severity == .warning && byID["snow:sla:s2"]?.name == "SLA at risk: Response P3 on INC0010002", "at-risk SLA")
        #expect(byID["snow:sla:s3"] == nil && result.alerts.count == 6, "healthy SLA omitted")
        #expect(result.checks.isEmpty && !result.retainPreviousAlerts, "complete result")

        let hundred = Data(("{\"result\":[" + (1...100).map { "{\"sys_id\":\"i\($0)\",\"priority\":\"4\"}" }.joined(separator: ",") + "]}").utf8)
        let truncated = try ServiceNow.result(incidents: hundred, slas: .success(Data(#"{"result":[]}"#.utf8)), base: base)
        #expect(truncated.alerts.count == 100 && truncated.checks.map(\.id) == ["snow:incident-limit"] && truncated.checks[0].state == .unknown
                && truncated.checks[0].display == "Incomplete" && truncated.retainPreviousAlerts, "100 rows is incomplete")

        let login = Data("<html><head><title>Log in</title></head><body></body></html>".utf8)
        #expect(throws: FetchError.unexpectedResponse) { try ServiceNow.result(incidents: login, slas: .success(slas), base: base) }
        for failure in [Result<Data, Error>.failure(FetchError.http(403)), .success(login)] {
            let partial = try ServiceNow.result(incidents: incidents, slas: failure, base: base)
            #expect(partial.alerts.count == 4 && partial.checks.map(\.id) == ["snow:sla"] && partial.checks[0].state == .unknown
                    && partial.retainPreviousAlerts, "a failing SLA request keeps cached SLA alerts")
        }
    }

    @Test("ServiceNow request and URL") func serviceNowRequest() throws {
        let base = "https://acme.service-now.com"
        let source = Source(kind: .servicenow, url: base, auth: .basic, username: "reader")
        let request = try #require(source.request(credentials: Credentials(password: "fixture")))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("reader:fixture".utf8).base64EncodedString(), "basic auth")
        let url = try #require(request.url)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
        #expect(url.host == "acme.service-now.com" && url.path == "/api/now/table/incident", "incident table")
        #expect(item("sysparm_query") == "active=true^assigned_to=javascript:gs.getUserID()^ORassignment_groupDYNAMICd6435e965f510100a9ad2572f2b47744^ORDERBYDESCsys_created_on",
                "mine or my groups, newest first")
        #expect(item("sysparm_display_value") == "true" && item("sysparm_limit") == "100" && item("sysparm_fields")?.contains("priority") == true, "parameters")
        #expect(SourceKind.servicenow.group == .incidents && SourceKind.servicenow.defaultURL == nil && SourceKind.servicenow.authMethods == [.basic, .browser], "kind")
        let n = SourceKind.servicenow.integration
        #expect(n.normalize("https://acme.service-now.com/now/nav/ui/home") == base && n.normalize("https://acme.service-now.com/nav_to.do?uri=incident.do%3Fsys_id%3Dabc") == base
                && n.normalize("acme.service-now.com/") == base && n.normalize("  ") == "", "pasted pages become the instance")
    }

    @Test("ServiceNow browser session: headers, cookies, expiry, nothing exported") func serviceNowSession() throws {
        let base = "https://acme.service-now.com", host = "acme.service-now.com"
        let session = BrowserSession(host: host, cookies: ["JSESSIONID": "j1", "glide_user_route": "r1"], token: "ck1")
        let source = Source(kind: .servicenow, url: base, auth: .browser)
        #expect(source.usesStoredSecret && (try? source.validate()) != nil, "kept in the Keychain")
        #expect(throws: SourceError.self) { try Source(kind: .prometheus, url: "https://p.example.com", auth: .browser).validate() }
        let request = try #require(source.request(credentials: Credentials(session: session)))
        #expect(request.value(forHTTPHeaderField: "Cookie") == "JSESSIONID=j1; glide_user_route=r1"
                && request.value(forHTTPHeaderField: "X-UserToken") == "ck1" && !request.httpShouldHandleCookies, "cookie header and user token")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil, "no basic auth")
        let moved = try #require(Source(kind: .servicenow, url: "https://other.service-now.com", auth: .browser).request(credentials: Credentials(session: session)))
        #expect(moved.value(forHTTPHeaderField: "Cookie") == nil && moved.value(forHTTPHeaderField: "X-UserToken") == nil, "never sent to another host")
        for other in ["http://acme.service-now.com", "https://acme.service-now.com:8443"] {
            var request = URLRequest(url: URL(string: other + "/api/now/table/incident")!)
            session.authorize(&request)
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "X-UserToken") == nil, "not to \(other)")
        }
        var explicitPort = URLRequest(url: URL(string: "https://acme.service-now.com:443/api")!)
        session.authorize(&explicitPort)
        #expect(explicitPort.value(forHTTPHeaderField: "Cookie") != nil, ":443 is the same origin")
        let plain = BrowserSession(scheme: "http", host: host, cookies: ["JSESSIONID": "j1"], token: "ck1")
        var overHTTP = URLRequest(url: URL(string: "http://acme.service-now.com/api")!)
        plain.authorize(&overHTTP)
        #expect(overHTTP.value(forHTTPHeaderField: "Cookie") == nil, "an http session is never used")
        #expect(throws: SourceError.self) { try Source(kind: .servicenow, url: "http://acme.service-now.com", auth: .browser).validate() }
        #expect(throws: SourceError.self) { try Source(kind: .servicenow, url: "http://localhost:8080", auth: .browser).validate() }
        var secure = cookie("JSESSIONID", host).properties!
        secure[.secure] = "TRUE"
        let overPlain = BrowserSession(cookies: [HTTPCookie(properties: secure)!, cookie("route", host)], url: URL(string: "http://acme.service-now.com")!, token: nil)
        #expect(overPlain?.cookies == ["route": "route-v"], "a Secure cookie isn't taken for plain http")

        func cookie(_ name: String, _ domain: String, expires: Date? = nil) -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: name + "-v", .domain: domain, .path: "/"]
            if let expires { properties[.expires] = expires }
            return HTTPCookie(properties: properties)!
        }
        let picked = try #require(BrowserSession(cookies: [cookie("JSESSIONID", host), cookie("BIGip", ".service-now.com"),
                                              cookie("ESTSAUTH", "login.microsoftonline.com"), cookie("old", host, expires: now - 60),
                                              cookie("evil", "acme.service-now.com.example.com")], url: URL(string: base)!, token: "", now: now))
        #expect(picked.cookies == ["JSESSIONID": "JSESSIONID-v", "BIGip": "BIGip-v"] && picked.token == nil, "only the instance's live cookies")
        #expect(picked.scheme == "https" && picked.host == host && picked.port == 443, "bound to scheme, host and port")

        #expect(BrowserSession(encoded: session.encoded) == session && BrowserSession(encoded: "a password") == nil
                && BrowserSession(encoded: BrowserSession(host: host, cookies: [:], token: "t").encoded) == nil, "Keychain round trip")
        #expect(!"\(session)".contains("j1") && !"\(session)".contains("ck1"), "printing it shows no values")

        var refreshed = session
        let url = try #require(URL(string: base + "/api/now/table/incident"))
        let rotated = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Set-Cookie": "JSESSIONID=j2; Path=/; Secure; HttpOnly"]))
        let changed = refreshed.update(from: rotated)
        #expect(changed && refreshed.cookies == ["JSESSIONID": "j2", "glide_user_route": "r1"], "updated cookies are kept")
        let again = refreshed.update(from: rotated)
        #expect(!again, "same cookies, nothing to store")
        let downgraded = try #require(HTTPURLResponse(url: URL(string: "http://acme.service-now.com/")!, statusCode: 200, httpVersion: nil, headerFields: ["Set-Cookie": "JSESSIONID=plain"]))
        let fromHTTP = refreshed.update(from: downgraded)
        #expect(!fromHTTP && refreshed.cookies["JSESSIONID"] == "j2", "an http answer from the same host is ignored")
        let foreign = try #require(HTTPURLResponse(url: URL(string: "https://idp.example.com/")!, statusCode: 200, httpVersion: nil, headerFields: ["Set-Cookie": "JSESSIONID=x"]))
        let other = refreshed.update(from: foreign)
        #expect(!other && refreshed.cookies["JSESSIONID"] == "j2", "another host's cookies are ignored")
        let deleted = refreshed.update(from: try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                                         headerFields: ["Set-Cookie": "glide_user_route=; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT"])))
        #expect(deleted && refreshed.cookies == ["JSESSIONID": "j2"], "a deleted cookie goes")

        let json = Data(#"{"result":[]}"#.utf8)
        let login = Data("\n <html><head><title>Log in</title></head></html>".utf8)
        #expect(ServiceNow.sessionError(status: 200, contentType: "application/json", body: json) == nil, "JSON is a live session")
        #expect(ServiceNow.sessionError(status: 200, contentType: "text/html;charset=UTF-8", body: login) == ServiceNow.signedOut, "login page")
        #expect(ServiceNow.sessionError(status: 200, contentType: nil, body: login) == ServiceNow.signedOut, "login page without a type")
        #expect(ServiceNow.sessionError(status: 401, contentType: "application/json",
                                        body: Data(#"{"error":{"message":"User Not Authenticated","detail":"Required to provide Auth information"},"status":"failure"}"#.utf8)) == ServiceNow.signedOut, "401")
        #expect(ServiceNow.sessionError(status: 302, contentType: nil, body: Data()) == ServiceNow.signedOut, "redirect to sign-on")
        #expect(ServiceNow.sessionError(status: 200, contentType: "application/json", body: Data(#"{"error":{"message":"Session expired"}}"#.utf8)) == ServiceNow.signedOut, "JSON session error")
        #expect(ServiceNow.sessionError(status: 403, contentType: "application/json", body: Data(#"{"error":{"message":"Forbidden"}}"#.utf8)) == ServiceNow.signedOut, "403")
        #expect(ServiceNow.sessionError(status: 403, contentType: "application/json", body: Data(#"{"error":{"message":"User Not Authorized","detail":"ACL"}}"#.utf8)) == nil, "an ACL is no expiry")

        let alert = Alert(id: "snow:a1", name: "Mail down", severity: .critical)
        let merged = SnapshotMerge.merge(previous: ok(source, [alert]), result: Result<SourceResult, Error>.failure(ServiceNow.signedOut), now: now)
        #expect(merged.source.alerts.map { $0.id } == ["snow:a1"] && merged.ended.isEmpty && merged.source.error == "Session expired · sign in again in Settings",
                "expiry keeps cached alerts and says what to do")

        let exported = String(decoding: try Backup.export([source]), as: UTF8.self) + String(decoding: try Store.encoder.encode(source), as: UTF8.self)
        #expect(exported.contains("\"browser\"") && !exported.contains("j1") && !exported.contains("ck1") && !exported.contains("JSESSIONID"), "no session in exports")
    }

    @Test("A CI source with every repo refused goes offline") func ciOffline() async {
        let closed = listener(); close(closed.fd)
        let offline = Source(kind: .githubActions, url: "http://127.0.0.1:\(closed.port)", auth: .bearer, repos: ["o/a@main", "o/b@main"])
        do {
            _ = try await Fetcher.fetch(for: offline, credentials: Credentials(token: "t"))
            Issue.record("every repo refused must take the source offline")
        } catch {
            #expect(error as? FetchError == .transport("Connection refused"), "same transport error on every repo: \(error)")
        }
    }

    /// Reaches real hosts on the internet, so it only runs with `VELTO_NET=1 swift test`.
    @Test("Live probes and status page presets", .enabled(if: ProcessInfo.processInfo.environment["VELTO_NET"] != nil))
    func network() async {
        for p in [Probe(type: .tls, target: "github.com"), Probe(type: .tls, target: "expired.badssl.com"), Probe(type: .http, target: "https://example.com"), Probe(type: .dns, target: "github.com")] {
            let c = await ProbeRunner.run(p, skipTLSVerify: false)
            FileHandle.standardError.write(Data("\(p.type) \(p.target): \(c.state) \(c.display) \(c.message ?? "")\n".utf8))
        }
        for preset in Statuspage.presets {
            do {
                let result = try await Fetcher.fetch(for: Source(name: preset.name, kind: .statuspage, url: preset.url), credentials: Credentials())
                FileHandle.standardError.write(Data("status page \(preset.name): \(result.alerts.count) alerts\n".utf8))
            } catch {
                Issue.record("status page \(preset.name) failed: \(error)")
            }
        }
    }
}

extension IntegrationTests {
    @Test("Adding a source twice keeps one (#94)") func addTwice() {
        var config = Config()
        let suggestion = Source(name: "Docker", kind: .docker)
        let first = config.add(suggestion)
        let second = config.add(suggestion)
        #expect(first && !second, "same id")
        #expect(config.sources.count == 1)
    }
}

@Suite struct SecurityIntegrationTests {
    @Test("#17: only real container IDs reach docker inspect") func dockerIDs() {
        let hex = String(repeating: "ab12", count: 16)
        func exited(_ id: String) -> Docker.Container {
            Docker.Container(id: id, name: id, image: "x", state: "exited", status: "Exited (1) 2 minutes ago", labels: [:])
        }
        #expect(Docker.needsInspect([exited("abc; touch /tmp/x"), exited(hex)]) == [hex])
        #expect(Docker.needsInspect([exited("$(reboot)")]).isEmpty)
        #expect(!Docker.isContainerID("ABCDEF123456") && Docker.isContainerID("abcdef123456"))
    }

    @Test("#93: a URL with credentials in it is not used") func userInfo() {
        let source = Source(name: "Kuma", kind: .uptimeKuma, url: "https://u:p@h.io")
        #expect(source.baseURL == nil && source.hasUserInfo)
        #expect(!source.isComplete, "the source waits for a clean URL")
        #expect(Source(kind: .prometheus, url: "https://h.io/").baseURL == "https://h.io")
        var alert = Alert(id: "1", name: "Down", severity: .critical, labels: ["monitor_id": "7"])
        if let base = source.baseURL { alert.url = base }
        #expect(alert.url?.contains("p@") != true, "no password in alert links")
        #expect(Source(kind: .grafana, url: "https://admin:pw@grafana.local").grafanaBase == nil)
    }

    @Test("#112: the gh suggestion asks for the github.com token") func ghHost() {
        #expect(GitHubActions.tokenCommand.contains("--hostname github.com"))
    }

    @Test("#49: tool variables only for their own server and auth method") func environment() {
        let mimir = Source(kind: .mimir, url: "https://mimir.example.com/prometheus", auth: .basic)
        let names = EnvironmentCredentials.names(for: mimir, address: "https://mimir.example.com")
        #expect(names?.secret == "MIMIR_API_KEY" && names?.user == "MIMIR_API_USER")

        var bearer = mimir
        bearer.auth = .bearer
        let bearerNames = EnvironmentCredentials.names(for: bearer, address: "https://mimir.example.com")
        #expect(bearerNames?.secret == "MIMIR_AUTH_TOKEN" && bearerNames?.user == nil, "a bearer source gets no basic password")

        #expect(EnvironmentCredentials.names(for: mimir, address: "https://other.example.com") == nil, "another host")
        #expect(EnvironmentCredentials.names(for: mimir, address: "http://mimir.example.com") == nil, "another scheme")
        #expect(EnvironmentCredentials.names(for: mimir, address: nil) == nil, "no address set")
        let loki = Source(kind: .loki, url: "https://loki.example.com", auth: .bearer)
        #expect(EnvironmentCredentials.names(for: loki, address: "loki.example.com:443")?.secret == "LOKI_BEARER_TOKEN")
        #expect(EnvironmentCredentials.names(for: Source(kind: .prometheus, url: "https://p", auth: .basic), address: "https://p") == nil,
                "kinds without variables")
    }
}

extension IntegrationTests {
    @Test("Redirects to another origin drop credentials") func redirectCredentials() throws {
        let origin = try #require(URL(string: "https://gitlab.example.com/api/v4/projects"))
        var request = URLRequest(url: try #require(URL(string: "https://evil.example.net/steal")))
        for (name, value) in ["Authorization": "Bearer t", "PRIVATE-TOKEN": "glpat", "X-Api-Key": "k", "Cookie": "JSESSIONID=1",
                              "X-UserToken": "ck", "Accept": "application/json", "X-Scope-OrgID": "team"] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let other = Fetcher.redirected(request, from: origin)
        #expect(other.allHTTPHeaderFields == ["Accept": "application/json", "X-Scope-OrgID": "team"] && !other.httpShouldHandleCookies,
                "another host gets no credentials: \(other.allHTTPHeaderFields ?? [:])")
        for target in ["http://gitlab.example.com/api", "https://gitlab.example.com:8443/api"] {
            var moved = request
            moved.url = URL(string: target)
            #expect(Fetcher.redirected(moved, from: origin).value(forHTTPHeaderField: "Authorization") == nil, "not to \(target)")
        }
        var same = request
        same.url = URL(string: "https://GitLab.example.com:443/api/v4/projects?page=2")
        #expect(Fetcher.redirected(same, from: origin).value(forHTTPHeaderField: "PRIVATE-TOKEN") == "glpat", "same origin keeps them")
    }

    @Test("Credentials over plain http only to this Mac") func plainHTTP() throws {
        let lan = Source(kind: .prometheus, url: "http://prom.lan:9090", auth: .bearer)
        #expect(lan.plainHTTPProblem != nil && (try? lan.validate()) == nil, "a token over http to another host is refused")
        for url in ["http://localhost:9090", "http://127.0.0.1:9090", "http://[::1]:9090", "https://prom.lan"] {
            #expect(Source(kind: .prometheus, url: url, auth: .bearer).plainHTTPProblem == nil, "\(url)")
        }
        #expect(Source(kind: .prometheus, url: "http://prom.lan:9090").plainHTTPProblem == nil, "no credentials, no problem")
        #expect(Source(kind: .gitlab, url: "http://gitlab.lan", auth: .apiKey).plainHTTPProblem != nil, "API keys too")
        #expect(Source.isLoopback("127.10.0.1") && !Source.isLoopback("127.0.0.1.example.com") && !Source.isLoopback("10.0.0.1"), "loopback")
        var renamed = lan
        renamed.name = "renamed"
        renamed.enabled = false
        #expect(throws: Never.self) { try renamed.validate(old: lan) }
        var moved = lan
        moved.url = "http://other.lan:9090"
        #expect(throws: SourceError.self) { try moved.validate(old: lan) }
    }
}
