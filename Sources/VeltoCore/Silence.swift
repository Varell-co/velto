import Foundation

/// Upstream silences, for Alertmanager and Grafana sources. Sent by the app only: `velto silence` asks the app.
public enum SilenceRequest {
    public static let comment = "Silenced from Velto"

    /// POST `{base}/api/v2/silences` matching the alert's full label set exactly, so only this alert is
    /// silenced, never a look-alike from another instance.
    public static func make(source: Source, alert: Alert, until: Date, now: Date = Date(), user: String,
                            credentials: Credentials = Credentials()) -> URLRequest? {
        guard !alert.labels.isEmpty else { return nil }
        return make(source: source, matchers: alert.labels.sorted { $0.key < $1.key }.map { LabelMatcher($0.key, .equal, $0.value) },
                    until: until, now: now, user: user, credentials: credentials)
    }

    /// DELETE `{base}/api/v2/silence/{id}`: the Undo.
    public static func expire(source: Source, id: String, credentials: Credentials = Credentials()) -> URLRequest? {
        guard let base = source.alertmanagerBase, let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: base + "/api/v2/silence/" + escaped) else { return nil }
        var request = source.request(for: url, credentials: credentials)
        request.httpMethod = "DELETE"
        return request
    }

    /// `{"silenceID": "…"}`.
    public static func silenceID(from data: Data) throws -> String {
        struct Response: Decodable { let silenceID: String }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { throw FetchError.unexpectedResponse }
        return response.silenceID
    }
}
