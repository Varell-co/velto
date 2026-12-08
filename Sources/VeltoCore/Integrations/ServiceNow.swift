import Foundation

/// ServiceNow Table API: active incidents assigned to the user or one of their groups, and the SLAs on
/// them that are breached or at risk. Basic auth with a read-only user, or a session signed in from
/// Velto's own browser window for instances behind single sign-on (`BrowserSession`).
public struct ServiceNow: Integration {
    public init() {}
    public var kind: SourceKind { .servicenow }
    public var label: String { "ServiceNow" }
    public var group: IntegrationGroup { .incidents }
    public var urlPrompt: String { "https://instance.service-now.com" }
    public var authMethods: [AuthMethod] { [.basic, .browser] }

    /// The browser session is gone; the editor's Sign In button gets a new one. Cached alerts stay.
    public static let signedOut = FetchError.credentials("Session expired · sign in again in Settings")
    public static let notSignedIn = FetchError.credentials("Not signed in · sign in in Settings")

    public static let limit = 100
    /// Assigned to me, or assignment group is (dynamic) "One of My Groups". The sys_id is the built-in
    /// dynamic filter, the same on every instance, not a group.
    static func mine(_ prefix: String = "") -> String {
        "\(prefix)assigned_to=javascript:gs.getUserID()^OR\(prefix)assignment_groupDYNAMICd6435e965f510100a9ad2572f2b47744"
    }
    static let incidentQuery = "active=true^" + mine() + "^ORDERBYDESCsys_created_on"
    static let slaQuery = "active=true^task.sys_class_name=incident^" + mine("task.")
    static let incidentFields = "number,short_description,priority,state,sys_id,sys_created_on,opened_at,assignment_group,assigned_to,sys_class_name"
    static let slaFields = "sys_id,sla,task,has_breached,business_percentage"

    public func endpoint(for source: Source) -> URL? {
        source.baseURL.flatMap { Self.tableURL($0, table: "incident", query: Self.incidentQuery, fields: Self.incidentFields) }
    }

    static func tableURL(_ base: String, table: String, query: String, fields: String) -> URL? {
        let params = [("sysparm_query", query), ("sysparm_display_value", "true"), ("sysparm_exclude_reference_link", "true"),
                      ("sysparm_fields", fields), ("sysparm_limit", String(limit))]
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~,")
        let query = params.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: unreserved) ?? $0.1)" }.joined(separator: "&")
        return URL(string: "\(base)/api/now/table/\(table)?\(query)")
    }

    /// A pasted page (`/now/nav/ui/home`, `/nav_to.do?uri=...`) becomes the instance origin.
    public func normalize(_ url: String) -> String {
        URLText.trimmed(url).isEmpty ? "" : URLText.origin(url)
    }

    /// Incidents decide whether the source is offline. A failing SLA request (often a missing ACL on
    /// task_sla) only marks its own check, and cached SLA alerts are kept rather than resolved.
    public func fetch(_ source: Source, credentials: Credentials) async throws -> SourceResult {
        guard let base = source.baseURL,
              let slaURL = Self.tableURL(base, table: "task_sla", query: Self.slaQuery, fields: Self.slaFields) else { throw FetchError.invalidURL }
        async let slas: Result<Data, Error> = {
            do { return .success(try await Self.get(slaURL, source, credentials)) }
            catch { return .failure(error) }
        }()
        guard let incidentURL = endpoint(for: source) else { throw FetchError.invalidURL }
        let incidents = try await Self.get(incidentURL, source, credentials)
        return try Self.result(incidents: incidents, slas: await slas, base: base)
    }

    /// One Table API read. Over a browser session redirects aren't followed (the cookies would go along),
    /// every answer is checked for an expired session, and cookies the instance updated are handed back.
    static func get(_ url: URL, _ source: Source, _ credentials: Credentials) async throws -> Data {
        let request = source.request(for: url, credentials: credentials)
        guard source.auth == .browser else { return try await Fetcher.send(request, for: source) }
        guard var session = credentials.session else { throw notSignedIn }
        guard url.scheme?.lowercased() == "https" else { throw FetchError.credentials("Sign in with browser needs an https:// URL") }
        guard session.matches(url) else { throw signedOut }
        let (data, response) = try await Fetcher.response(request, for: source, respectRateLimit: true, followRedirects: false)
        if session.update(from: response), let updated = credentials.sessionUpdated { updated(session) }
        if let error = sessionError(status: response.statusCode, contentType: response.value(forHTTPHeaderField: "Content-Type"), body: data) {
            throw error
        }
        guard (200..<300).contains(response.statusCode) else { throw FetchError.http(response.statusCode) }
        return data
    }

    /// Whether an answer over a browser session means it has expired: 401, a redirect (to the login page or
    /// single sign-on), an HTML page where JSON belongs, or a JSON error about authentication. A 403 is
    /// expiry too, unless the instance says the user may not read the table (an ACL, e.g. on task_sla).
    static func sessionError(status: Int, contentType: String?, body: Data) -> FetchError? {
        struct Failure: Decodable {
            struct Detail: Decodable { let message: String?; let detail: String? }
            let error: Detail?
        }
        let failure = (try? JSONDecoder().decode(Failure.self, from: body))?.error
        let text = [failure?.message, failure?.detail].compactMap { $0 }.joined(separator: " ").lowercased()
        if status == 403 { return text.contains("not authorized") ? nil : signedOut }
        if status == 401 || (300..<400).contains(status) { return signedOut }
        let first = body.first { ![9, 10, 13, 32].contains($0) }
        if contentType?.lowercased().contains("html") == true || first == UInt8(ascii: "<") { return signedOut }
        if ["session", "not authenticated", "auth information"].contains(where: text.contains) { return signedOut }
        return nil
    }

    /// A Table API value: a plain string, number or bool, or a `{value, display_value}` object
    /// (`sysparm_display_value=all`, or a reference without `exclude_reference_link`).
    struct Field: Decodable {
        var value: String?
        var display: String?
        var text: String? { (display ?? value)?.nonEmpty }

        init(from decoder: Decoder) throws {
            if let c = try? decoder.singleValueContainer() {
                if let s = try? c.decode(String.self) { value = s; return }
                if let n = try? c.decode(Double.self) { value = String(n); return }
                if let b = try? c.decode(Bool.self) { value = String(b); return }
            }
            struct Pair: Decodable { let value: String?; let display_value: String? }
            let pair = try? Pair(from: decoder)
            value = pair?.value; display = pair?.display_value
        }

        /// The leading digit of "1 - Critical" or "1".
        var level: Int? { [value, display].lazy.compactMap { $0?.trimmingCharacters(in: .whitespaces).first?.wholeNumberValue }.first }
        var number: Double? { [value, display].lazy.compactMap { $0.flatMap { Double($0.replacingOccurrences(of: ",", with: "")) } }.first }
        var isTrue: Bool { [value, display].contains { $0?.lowercased() == "true" } }

        /// Display dates come in the user's time zone and format; only the default format is read, as local time.
        var date: Date? {
            if let value, let date = Self.parse(value, utc: display != nil) { return date }
            return display.flatMap { Self.parse($0, utc: false) }
        }

        static func parse(_ text: String, utc: Bool) -> Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = utc ? TimeZone(secondsFromGMT: 0) : .current
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.date(from: text)
        }
    }

    private struct Response<Row: Decodable>: Decodable { let result: [Row] }

    private struct Incident: Decodable {
        let sys_id: Field
        let number: Field?
        let short_description: Field?
        let priority: Field?
        let assignment_group: Field?
        let assigned_to: Field?
        let opened_at: Field?
        let sys_created_on: Field?
    }

    private struct TaskSLA: Decodable {
        let sys_id: Field
        let sla: Field?
        let task: Field?
        let has_breached: Field?
        let business_percentage: Field?
    }

    /// An HTML login page (SSO in front of the instance) answers 200 too; it must not read as zero rows.
    private static func rows<Row: Decodable>(_ data: Data) throws -> [Row] {
        guard let response = try? JSONDecoder().decode(Response<Row>.self, from: data) else { throw FetchError.unexpectedResponse }
        return response.result
    }

    static func result(incidents: Data, slas: Result<Data, Error>, base: String) throws -> SourceResult {
        let incidents: [Incident] = try rows(incidents)
        var alerts = incidents.compactMap { alert($0, base: base) }
        var checks: [Check] = []
        var retain = incidents.count >= limit
        if retain { checks.append(incomplete("snow:incident-limit", "Incidents", "\(limit) or more open incidents")) }
        switch slas.flatMap({ data in Result { try rows(data) as [TaskSLA] } }) {
        case .success(let slas):
            alerts += slas.compactMap { alert($0, base: base) }
            if slas.count >= limit {
                retain = true
                checks.append(incomplete("snow:sla-limit", "SLAs", "\(limit) or more active SLAs"))
            }
        case .failure(let error):
            retain = true
            checks.append(Check(id: "snow:sla", name: "SLAs", display: "error", state: .unknown, message: error.localizedDescription))
        }
        var result = SourceResult(alerts: alerts.sorted(by: AlertParser.order), checks: checks)
        result.retainPreviousAlerts = retain
        return result
    }

    private static func incomplete(_ id: String, _ name: String, _ message: String) -> Check {
        Check(id: id, name: name, display: "Incomplete", state: .unknown, message: message)
    }

    static func link(_ base: String, table: String, id: String) -> String {
        "\(base)/nav_to.do?uri=\(table).do?sys_id=\(id)"
    }

    /// Priority 1 and 2 are critical, 3 a warning, 4 and 5 info.
    private static func alert(_ incident: Incident, base: String) -> Alert? {
        guard let id = incident.sys_id.value?.nonEmpty else { return nil }
        let severity: Severity = switch incident.priority?.level {
        case 1, 2: .critical
        case 3: .warning
        default: .info
        }
        return Alert(id: "snow:\(id)", name: incident.short_description?.text ?? "Untitled incident", severity: severity,
                     severityLabel: incident.priority?.text, target: incident.assignment_group?.text ?? incident.assigned_to?.text,
                     summary: incident.number?.text, activeAt: (incident.opened_at ?? incident.sys_created_on)?.date,
                     url: link(base, table: "incident", id: id))
    }

    /// Breached is critical, 75% or more of the business time used is a warning, anything else is no alert.
    private static func alert(_ sla: TaskSLA, base: String) -> Alert? {
        guard let id = sla.sys_id.value?.nonEmpty else { return nil }
        let breached = sla.has_breached?.isTrue == true
        guard breached || (sla.business_percentage?.number ?? 0) >= 75 else { return nil }
        let name = sla.sla?.text ?? "SLA", task = sla.task?.text ?? "task"
        return Alert(id: "snow:sla:\(id)", name: "\(breached ? "SLA breached" : "SLA at risk"): \(name) on \(task)",
                     severity: breached ? .critical : .warning, severityLabel: breached ? "breached" : "at risk",
                     summary: sla.business_percentage?.number.map { "\(Int($0))% of business time used" },
                     url: link(base, table: "task_sla", id: id))
    }
}


/// A ServiceNow session signed in from Velto's own browser window: the cookies the instance host receives
/// and the page's user token (`g_ck`), sent as `X-UserToken`. Lives in the Keychain as JSON, like a
/// password; never in the config, backups, snapshots or logs.
public struct BrowserSession: Codable, Equatable, Sendable, CustomStringConvertible {
    /// The instance signed in to: scheme, host and port. Requests anywhere else, including plain http to the
    /// same host or another port on it, get neither cookies nor token, so a URL edited to another server
    /// never receives this session. Only https sessions are used at all.
    public var scheme: String
    public var host: String
    public var port: Int
    /// Cookie name to value.
    public var cookies: [String: String]
    public var token: String?

    public init(scheme: String = "https", host: String, port: Int? = nil, cookies: [String: String], token: String?) {
        self.scheme = scheme.lowercased()
        self.host = host.lowercased()
        self.port = port ?? Self.defaultPort(self.scheme)
        self.cookies = cookies
        self.token = token?.nonEmpty
    }

    /// The cookies of `all` that `url`'s host receives and that haven't expired. Single sign-on cookies of
    /// other hosts stay behind, and a `Secure` cookie is only taken for an https instance.
    public init?(cookies all: [HTTPCookie], url: URL, token: String?, now: Date = Date()) {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        var picked: [String: String] = [:]
        for cookie in all where Self.matches(cookie.domain, host: host) && (cookie.expiresDate.map { $0 > now } ?? true)
            && (!cookie.isSecure || scheme == "https") {
            picked[cookie.name] = cookie.value
        }
        self.init(scheme: scheme, host: host, port: url.port, cookies: picked, token: token)
    }

    /// A stored session without scheme and port (from before they were recorded) is no session: sign in again.
    public init?(encoded: String) {
        guard let session = try? JSONDecoder().decode(Self.self, from: Data(encoded.utf8)), !session.cookies.isEmpty else { return nil }
        self = session
    }

    static func defaultPort(_ scheme: String) -> Int { scheme == "http" ? 80 : 443 }

    /// Whether `url` is this instance over https: same scheme, host and port. Cookies the instance marked
    /// `Secure` must never travel over plain http, and the Cookie header is set by hand, so https is required.
    public func matches(_ url: URL?) -> Bool {
        guard let url, let urlScheme = url.scheme?.lowercased(), urlScheme == "https", scheme == "https" else { return false }
        return urlScheme == scheme && url.host?.lowercased() == host && (url.port ?? Self.defaultPort(urlScheme)) == port
    }

    public var encoded: String {
        String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self)
    }

    /// Never the values: a session printed by mistake must not end up in a log.
    public var description: String { "BrowserSession(\(cookies.count) cookies)" }

    /// A cookie for `domain` is sent to `host`: the same host, or a subdomain of it.
    static func matches(_ domain: String, host: String) -> Bool {
        var domain = domain.lowercased()
        if domain.hasPrefix(".") { domain.removeFirst() }
        let host = host.lowercased()
        return !domain.isEmpty && (host == domain || host.hasSuffix("." + domain))
    }

    var cookieHeader: String {
        cookies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    /// The Cookie header is set by hand, so URLSession's own cookie handling is off.
    func authorize(_ request: inout URLRequest) {
        request.httpShouldHandleCookies = false
        guard matches(request.url) else { return }
        if !cookies.isEmpty { request.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        if let token, !token.isEmpty { request.setValue(token, forHTTPHeaderField: "X-UserToken") }
    }

    /// Takes the cookies an answer from the instance set or deleted. Returns whether anything changed.
    mutating func update(from response: HTTPURLResponse, now: Date = Date()) -> Bool {
        guard let url = response.url, matches(url) else { return false }
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String { fields[key] = value }
        }
        let before = cookies
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) where Self.matches(cookie.domain, host: host) {
            if let expires = cookie.expiresDate, expires <= now { cookies[cookie.name] = nil } else { cookies[cookie.name] = cookie.value }
        }
        return cookies != before
    }
}
