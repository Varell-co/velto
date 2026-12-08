import Foundation

/// Secrets resolved for one check. Kept out of `Source` so they never reach the config file or snapshot.
public struct Credentials: Sendable {
    public var token: String?
    public var password: String?
    /// Overrides `Source.username` when it is empty, e.g. from `LOKI_USERNAME`.
    public var username: String?
    /// A signed-in browser session, for `AuthMethod.browser`.
    public var session: BrowserSession?
    /// Called with the session after an answer updated its cookies, so the app can store them.
    public var sessionUpdated: (@Sendable (BrowserSession) -> Void)?
    public init(token: String? = nil, password: String? = nil, username: String? = nil,
                session: BrowserSession? = nil, sessionUpdated: (@Sendable (BrowserSession) -> Void)? = nil) {
        self.token = token; self.password = password; self.username = username
        self.session = session; self.sessionUpdated = sessionUpdated
    }
}

public enum FetchError: LocalizedError, Equatable {
    case invalidURL
    case http(Int)
    case rateLimited(until: Date)
    case unexpectedResponse
    case transport(String)
    case credentials(String)
    /// A local tool is missing, e.g. "docker not found · install Docker or OrbStack".
    case notInstalled(String)
    /// A local tool or service answered but can't be used right now, e.g. "Docker isn't running".
    case unavailable(String)

    /// Short, human and free of secrets: these end up in the menu, the CLI and the snapshot file.
    public var errorDescription: String? {
        switch self {
        case .invalidURL: "The URL is not valid"
        case .http(401): "401 Unauthorized · check the credentials"
        case .http(403): "403 Forbidden · check access for this tenant"
        case .http(404): "404 Not found · check the URL and source type"
        case .http(429): "429 Too Many Requests · rate limit reached"
        case .http(let code): "Server answered \(code)"
        case .rateLimited(let until): "Rate limited · retry \(Format.until(until))"
        case .unexpectedResponse: "Unexpected response · is this the right source type?"
        case .transport(let message): message
        case .credentials(let message): message
        case .notInstalled(let message): message
        case .unavailable(let message): message
        }
    }

    var retryUntil: Date? {
        if case .rateLimited(let until) = self { return until }
        return nil
    }
}

extension Source {
    /// The alerts endpoint for this source type, from its integration. Nil for kinds that read no alerts URL.
    public func alertsURL() -> URL? { kind.integration.endpoint(for: self) }

    /// Has what its kind needs: a usable URL, or for probes at least one target. Incomplete sources are skipped by the poller
    /// and left out of the snapshot.
    public var isComplete: Bool { kind.integration.isComplete(self) }
    /// What an incomplete source still needs. A URL that doesn't parse comes first, so a CI source with its
    /// repositories filled in doesn't ask for a repository.
    public var incompleteHint: String { kind.needsURL && baseURL == nil ? "Needs a URL" : kind.incompleteHint }
    /// Checked on every refresh: filled in and not switched off.
    public var isActive: Bool { enabled && isComplete }

    public func request(credentials: Credentials) -> URLRequest? {
        alertsURL().map { request(for: $0, credentials: credentials) }
    }

    /// Any request to this source: same auth, same tenant, no caching.
    public func request(for url: URL, credentials: Credentials) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in kind.integration.headers { request.setValue(value, forHTTPHeaderField: name) }
        authorize(&request, credentials: credentials)
        return request
    }

    public func authorize(_ request: inout URLRequest, credentials: Credentials) {
        switch auth {
        case .none: break
        case .bearer, .command:
            if let token = credentials.token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        case .apiKey:
            if let key = credentials.token, !key.isEmpty { kind.integration.authorize(apiKey: key, &request) }
        case .basic:
            let user = username.isEmpty ? (credentials.username ?? "") : username
            let pair = Data("\(user):\(credentials.password ?? "")".utf8).base64EncodedString()
            request.setValue("Basic \(pair)", forHTTPHeaderField: "Authorization")
        case .browser:
            credentials.session?.authorize(&request)
        }
        let org = orgID.trimmingCharacters(in: .whitespaces)
        if !org.isEmpty {
            if kind == .grafana { request.setValue(org, forHTTPHeaderField: "X-Grafana-Org-Id") }
            else if kind.usesTenant { request.setValue(org, forHTTPHeaderField: "X-Scope-OrgID") }
        }
    }
}

public enum AlertParser {
    private struct PrometheusResponse: Decodable {
        struct DataBlock: Decodable { let alerts: [Raw] }
        struct Raw: Decodable {
            let labels: [String: String]
            let annotations: [String: String]?
            let state: String
            let activeAt: String?
        }
        let data: DataBlock
    }

    private struct GrafanaAlert: Decodable {
        struct State: Decodable {
            let state: String?
            let mutedBy: [String]?
        }
        let labels: [String: String]
        let annotations: [String: String]?
        let startsAt: String?
        let fingerprint: String?
        let generatorURL: String?
        let status: State?
    }

    /// Prometheus `/api/v1/alerts` (also Mimir's ruler). Only `firing` counts; `pending` is not an alert yet.
    public static func prometheus(_ data: Data) throws -> [Alert] {
        guard let response = try? JSONDecoder().decode(PrometheusResponse.self, from: data) else { throw FetchError.unexpectedResponse }
        return response.data.alerts.filter { $0.state == "firing" }.map {
            alert(labels: $0.labels, annotations: $0.annotations ?? [:], activeAt: $0.activeAt, fingerprint: nil, url: nil)
        }.sorted(by: order)
    }

    /// Alertmanager v2 `/api/v2/alerts`: standalone, Mimir's, and Grafana's built-in one, which answers in the same shape.
    static func alertmanagerResult(_ data: Data, grouped: Bool = false) throws -> SourceResult {
        struct Group: Decodable { let alerts: [GrafanaAlert] }
        let decoder = JSONDecoder()
        let response = grouped ? (try? decoder.decode([Group].self, from: data))?.flatMap(\.alerts)
            : try? decoder.decode([GrafanaAlert].self, from: data)
        guard let response else { throw FetchError.unexpectedResponse }
        func parse(_ raw: GrafanaAlert) -> Alert {
            alert(labels: raw.labels, annotations: raw.annotations ?? [:], activeAt: raw.startsAt,
                  fingerprint: raw.fingerprint, url: raw.generatorURL)
        }
        var active: [String: Alert] = [:]
        var suppressed: [String: Alert] = [:]
        for raw in response {
            let muted = raw.status?.mutedBy?.isEmpty == false
            let state = raw.status?.state ?? "active"
            if state == "active", !muted {
                let alert = parse(raw)
                active[alert.id] = alert
                suppressed.removeValue(forKey: alert.id)
            } else if (state == "suppressed" || muted), suppressed.count < SnapshotMerge.alertLimit {
                let alert = parse(raw)
                if active[alert.id] == nil { suppressed[alert.id] = alert }
            }
        }
        return SourceResult(alerts: active.values.sorted(by: order), suppressedAlerts: Array(suppressed.values))
    }

    /// Worst first, then longest-firing first: the thing that needs attention sits on top.
    static func order(_ a: Alert, _ b: Alert) -> Bool {
        if a.severity != b.severity { return a.severity < b.severity }
        if a.activeAt != b.activeAt { return (a.activeAt ?? .distantFuture) < (b.activeAt ?? .distantFuture) }
        return (a.name, a.id) < (b.name, b.id)
    }

    private static func alert(labels: [String: String], annotations: [String: String], activeAt: String?, fingerprint: String?, url: String?) -> Alert {
        let severityLabel = labels["severity"] ?? labels["priority"]
        let target = ["instance", "pod", "service", "job", "namespace", "grafana_folder"].lazy.compactMap { labels[$0] }.first { !$0.isEmpty }
        let summary = ["summary", "description", "message"].lazy.compactMap { annotations[$0] }.first { !$0.isEmpty }
        return Alert(id: fingerprint ?? identity(labels), name: labels["alertname"] ?? "Unnamed alert",
                     severity: Severity(label: severityLabel), severityLabel: severityLabel, target: target,
                     summary: summary, activeAt: activeAt.flatMap(parseDate),
                     url: url?.nonEmpty, labels: labels, annotations: annotations)
    }

    /// Prometheus has no fingerprint in this API; the full label set is what makes an alert unique.
    static func identity(_ labels: [String: String]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325 // FNV-1a: stable across runs, unlike Hasher
        for byte in labels.sorted(by: { $0.key < $1.key }).map({ "\($0.key)=\($0.value)" }).joined(separator: "\u{1f}").utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    /// RFC 3339 with any number of fractional digits. Prometheus sends nanoseconds, which
    /// ISO8601DateFormatter does not accept, so the fraction is cut to milliseconds first.
    public static func parseDate(_ string: String) -> Date? {
        var s = string
        if let dot = s.firstIndex(of: "."), let end = s[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) {
            let digits = s[s.index(after: dot)..<end]
            s.replaceSubrange(s.index(after: dot)..<end, with: String((digits + "000").prefix(3)))
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = s.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        guard let date = formatter.date(from: s), date.timeIntervalSince1970 > 0 else { return nil } // Go's zero time means "unknown"
        return date
    }
}

/// Fetches one source. A fresh ephemeral session per check keeps cookies and caches out of the picture.
public enum Fetcher {
    /// One check of a source, by its integration.
    public static func fetch(for source: Source, credentials: Credentials) async throws -> SourceResult {
        var result = try await source.kind.integration.fetch(source, credentials: credentials)
        // Resolved here, once, so the menu, notifications, `velto alerts` and xbar all open the same link.
        if source.kind.supportsExploreLinks, !source.exploreURL.isEmpty || !source.generatorBaseURL.isEmpty {
            for index in result.alerts.indices {
                if let link = source.alertLink(result.alerts[index].url) { result.alerts[index].url = link.absoluteString }
            }
        }
        return result
    }

    /// Sends one request to a source and returns the body of a 2xx answer; anything else is a `FetchError`.
    public static func send(_ request: URLRequest, for source: Source) async throws -> Data {
        let (data, status) = try await exchange(request, for: source, respectRateLimit: true)
        guard (200..<300).contains(status) else { throw FetchError.http(status) }
        return data
    }

    /// Body and status of any answer, so callers can read an error body. Transport failures throw.
    public static func exchange(_ request: URLRequest, for source: Source) async throws -> (Data, Int) {
        try await exchange(request, for: source, respectRateLimit: false)
    }

    /// Reads the status and cancels the download once URLSession delivers the response.
    static func probeStatus(_ request: URLRequest, skipTLSVerify: Bool, followRedirects: Bool) async throws -> Int {
        let session = session(skipTLSVerify: skipTLSVerify, followRedirects: followRedirects)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, answer) = try await session.bytes(for: request)
            bytes.task.cancel()
            guard let response = answer as? HTTPURLResponse else { throw FetchError.unexpectedResponse }
            return response.statusCode
        } catch let error as URLError { throw FetchError.transport(message(for: error)) }
    }

    private static func session(skipTLSVerify: Bool, followRedirects: Bool = true) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        let delegate = SessionDelegate(skipTLSVerify: skipTLSVerify, followRedirects: followRedirects)
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    /// The request a redirect leads to. To another scheme, host or port it goes without credentials: a
    /// token, API key, password or session cookie is meant for the server it was set for, never for the
    /// one a redirect names, and never over plain http after https.
    static func redirected(_ request: URLRequest, from original: URL?) -> URLRequest {
        guard let original, let target = request.url, !sameOrigin(original, target) else { return request }
        var stripped = request
        for name in (request.allHTTPHeaderFields ?? [:]).keys where isCredential(header: name) {
            stripped.setValue(nil, forHTTPHeaderField: name)
        }
        stripped.httpShouldHandleCookies = false
        return stripped
    }

    /// Same scheme, host and port, with the scheme's default port filled in.
    public static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func origin(_ url: URL) -> (String, String, Int?)? {
            guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
            return (scheme, host, url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil))
        }
        guard let x = origin(a), let y = origin(b) else { return false }
        return x.0 == y.0 && x.1 == y.1 && x.2 == y.2
    }

    /// Headers that carry a secret: `Authorization`, cookies, and the API key headers integrations set
    /// (`PRIVATE-TOKEN`, `X-Api-Key`, `X-UserToken`). Matched by name, so a new integration's header
    /// with "token", "key", "auth", "session" or "secret" in its name is covered too.
    static func isCredential(header name: String) -> Bool {
        let name = name.lowercased()
        if ["authorization", "proxy-authorization", "cookie"].contains(name) { return true }
        return ["token", "key", "auth", "session", "secret", "password", "cookie"].contains { name.contains($0) }
    }

    private static func exchange(_ request: URLRequest, for source: Source, respectRateLimit: Bool) async throws -> (Data, Int) {
        let (data, http) = try await response(request, for: source, respectRateLimit: respectRateLimit, followRedirects: true)
        return (data, http.statusCode)
    }

    /// Body and full response of one answer. Without `followRedirects` a 3xx comes back as is: a request
    /// carrying session cookies must not repeat them to the host a redirect names.
    static func response(_ request: URLRequest, for source: Source, respectRateLimit: Bool,
                         followRedirects: Bool) async throws -> (Data, HTTPURLResponse) {
        let session = session(skipTLSVerify: source.skipTLSVerify, followRedirects: followRedirects)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (bytes, answer) = try await session.bytes(for: request)
            guard let http = answer as? HTTPURLResponse else { bytes.task.cancel(); throw FetchError.unexpectedResponse }
            if respectRateLimit, let error = rateLimit(http, now: Date()) { bytes.task.cancel(); throw error }
            if answer.expectedContentLength > Int64(responseLimit) { bytes.task.cancel(); throw tooLarge }
            return (try await collect(bytes, limit: responseLimit), http)
        }
        catch let error as URLError { throw FetchError.transport(message(for: error)) }
    }

    static func rateLimit(_ response: HTTPURLResponse, now: Date) -> FetchError? {
        let remaining = response.value(forHTTPHeaderField: "X-RateLimit-Remaining")
        let retry = response.value(forHTTPHeaderField: "Retry-After")
        guard response.statusCode == 429 || (response.statusCode == 403 && (remaining == "0" || retry != nil)) else { return nil }
        var dates: [Date] = []
        if let retry {
            if let seconds = TimeInterval(retry), seconds.isFinite, seconds >= 0 {
                dates.append(now.addingTimeInterval(seconds))
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let date = formatter.date(from: retry), date >= now { dates.append(date) }
            }
        }
        if remaining == "0", let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset"),
           let seconds = TimeInterval(reset), seconds.isFinite {
            let date = Date(timeIntervalSince1970: seconds)
            if date >= now { dates.append(date) }
        }
        return .rateLimited(until: dates.max() ?? now.addingTimeInterval(60))
    }

    /// The most a source may answer with. A real alert list is far smaller; past this a broken or hostile
    /// server would only eat memory.
    public static let responseLimit = 10 * 1024 * 1024
    static let tooLarge = FetchError.transport("Response too large · over 10 MB")

    /// Reads a body up to `limit` bytes; one byte more throws.
    public static func collect<S: AsyncSequence>(_ bytes: S, limit: Int) async throws -> Data where S.Element == UInt8 {
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw tooLarge }
            data.append(byte)
        }
        return data
    }

    static func message(for error: URLError) -> String {
        switch error.code {
        case .timedOut: "Timed out after 10s"
        case .cannotFindHost, .dnsLookupFailed: "Host not found · VPN?"
        case .cannotConnectToHost: "Connection refused"
        case .notConnectedToInternet: "No network connection"
        case .appTransportSecurityRequiresSecureConnection: "Plain http:// blocked by macOS · use https://"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            "TLS certificate not trusted"
        default: error.localizedDescription
        }
    }
}

private final class SessionDelegate: NSObject, URLSessionTaskDelegate {
    let skipTLSVerify: Bool
    let followRedirects: Bool

    init(skipTLSVerify: Bool, followRedirects: Bool) {
        self.skipTLSVerify = skipTLSVerify
        self.followRedirects = followRedirects
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard skipTLSVerify, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard followRedirects else { return nil }
        return Fetcher.redirected(request, from: task.originalRequest?.url)
    }
}
