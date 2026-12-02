import Foundation

protocol SilenceIntegration: Integration {
    func alertmanagerBase(for source: Source) -> String
}

extension SourceKind {
    public var canSilence: Bool { integration is any SilenceIntegration }
    /// Alertmanager v2 alerts carry a `generatorURL` that Explore and base URL settings can turn into a link.
    public var supportsExploreLinks: Bool { integration is AlertmanagerAPI }
}

extension Source {
    /// Where the Alertmanager v2 API lives, for silences.
    public var alertmanagerBase: String? {
        (kind.integration as? any SilenceIntegration)?.alertmanagerBase(for: self)
    }
}

/// Grafana Alerting and Alertmanager: both answer the Alertmanager v2 API, where Velto can also silence.
struct AlertmanagerAPI: SilenceIntegration {
    let kind: SourceKind
    var label: String { kind == .grafana ? "Grafana Alerting" : "Alertmanager" }
    var group: IntegrationGroup { .alerting }
    var urlPrompt: String { kind == .grafana ? "https://grafana.example.com" : "https://alertmanager.example.com" }
    var usesTenant: Bool { kind == .alertmanager }

    func alertmanagerBase(for source: Source) -> String {
        (source.baseURL ?? "") + (kind == .grafana ? "/api/alertmanager/grafana" : "")
    }

    func endpoint(for source: Source) -> URL? {
        guard source.baseURL != nil else { return nil }
        let path = kind == .grafana ? "/api/v2/alerts" : "/api/v2/alerts/groups"
        let muted = kind == .grafana ? "" : "&muted=true"
        return URL(string: alertmanagerBase(for: source) + path + "?active=true&silenced=true&inhibited=true" + muted)
    }

    func normalize(_ url: String) -> String {
        URLText.strip(URLText.dropQueryAndFragment(url),
                      suffixes: ["/api/v2/alerts/groups", "/api/v2/alerts", "/alerting/list", "/alerting"])
    }

    func fetch(_ source: Source, credentials: Credentials) async throws -> SourceResult {
        let data = try await fetchEndpoint(for: source, credentials: credentials)
        return try AlertParser.alertmanagerResult(data, grouped: kind != .grafana)
    }
}
