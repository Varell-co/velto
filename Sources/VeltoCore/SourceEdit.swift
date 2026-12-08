import Foundation

/// Rules for changing sources from the app: the editor, "Add Source" and the snapshot reset. Kept here,
/// out of the app target, so the checks can pin them down.
extension Source {
    /// Another scheme, host or port. The stored secret belongs to the old server.
    public static func serverChanged(_ old: Source, _ new: Source) -> Bool {
        let a = URLText.trimmed(old.url), b = URLText.trimmed(new.url)
        guard a.lowercased() != b.lowercased() else { return false }
        return !EnvironmentCredentials.sameServer(a, b)
    }

    /// `self` with every field that differs between `old` and `new` taken from `new`. The editor saves
    /// this way, so a field it did not touch keeps what another writer (the menu, the CLI) set meanwhile.
    /// A new stored property must be listed here too, or edits to it are never saved.
    public func applying(edit old: Source, _ new: Source) -> Source {
        var merged = self
        func take<T: Equatable>(_ field: WritableKeyPath<Source, T>) {
            if old[keyPath: field] != new[keyPath: field] { merged[keyPath: field] = new[keyPath: field] }
        }
        take(\.name); take(\.kind); take(\.url); take(\.orgID); take(\.auth); take(\.username); take(\.tokenCommand)
        take(\.datasourceUID)
        take(\.skipTLSVerify); take(\.linkURL); take(\.requires); take(\.queries); take(\.watchTargets); take(\.probes)
        take(\.thisMac); take(\.dockerContext); take(\.repos); take(\.enabled); take(\.notify); take(\.planLimit)
        take(\.notifyCheckBreaches)
        take(\.group)
        take(\.refreshSeconds); take(\.command); take(\.countInMenuBar); take(\.menuBarMinSeverity)
        take(\.exploreURL); take(\.exploreDatasource); take(\.generatorBaseURL)
        return merged
    }

    /// Whether a Test result still belongs to the editor: the test ran with `tested` and `testedSecret`, the
    /// editor now shows `current` and `currentSecret`. A late answer for values since edited isn't shown.
    public static func isCurrent(_ tested: Source, secret testedSecret: String, _ current: Source, secret currentSecret: String) -> Bool {
        tested == current && testedSecret == currentSecret
    }

    /// Whether going from `old` to `new` changes where alerts come from, so the cached ones must go.
    /// Name, links (dashboard, Explore, generator base), network condition, notification and menu bar settings, interval and thresholds don't; neither do
    /// pinned queries, target health, This Mac and plan limits, whose checks are replaced by the next check.
    public static func connectionChanged(_ old: Source, _ new: Source) -> Bool {
        func connection(_ source: Source) -> Source {
            var s = source
            s.name = ""; s.linkURL = ""; s.requires = nil; s.enabled = true; s.notify = .all; s.refreshSeconds = nil
            s.notifyCheckBreaches = false
            s.group = ""
            s.countInMenuBar = true; s.menuBarMinSeverity = nil
            s.exploreURL = ""; s.exploreDatasource = ""; s.generatorBaseURL = ""
            s.queries = []; s.watchTargets = false; s.thisMac = ThisMacSettings(); s.planLimit = PlanUsage.defaultLimit
            return s
        }
        return connection(old) != connection(new)
    }

    /// The editor switched this source to its current kind from `old`: the auth method becomes one the
    /// new kind offers, and a URL that is empty or still the old kind's default becomes the new default.
    /// A URL the user typed stays.
    public func switchingKind(from old: SourceKind) -> Source {
        var s = self
        s.auth = Self.supportedAuth(s.auth, for: kind)
        let trimmed = URLText.trimmed(url)
        if trimmed.isEmpty || old.defaultURL.map({ URLText.trimmed($0).caseInsensitiveCompare(trimmed) == .orderedSame }) == true {
            s.url = kind.defaultURL ?? ""
        }
        return s
    }

    /// `auth` when the kind offers it, else the kind's first method; `.none` for kinds without auth.
    static func supportedAuth(_ auth: AuthMethod, for kind: SourceKind) -> AuthMethod {
        let methods = kind.authMethods
        return methods.isEmpty ? .none : methods.contains(auth) ? auth : methods[0]
    }

    /// The source as Velto stores it: the URL in the kind's form with a scheme, settings that belong to
    /// other kinds back to their defaults, an auth method the kind offers and an interval of at least 5 s.
    /// The CLI, the control socket and imports all save through this; the editor applies the same rules.
    public func normalized() -> Source {
        var s = self
        let integration = kind.integration
        if kind.needsURL {
            let url = integration.normalize(s.url)
            s.url = url.isEmpty ? "" : URLText.withScheme(url)
        } else {
            s.url = ""
        }
        if !kind.usesTenant && kind != .grafana { s.orgID = "" }
        if kind != .grafana { s.datasourceUID = "" }
        s.auth = Self.supportedAuth(s.auth, for: kind)
        if !kind.supportsPinnedQueries { s.queries = [] }
        if !kind.supportsScrapeTargets { s.watchTargets = false }
        if kind != .probes { s.probes = [] }
        if kind != .thisMac { s.thisMac = ThisMacSettings() }
        if kind != .docker { s.dockerContext = "" }
        if kind != .command { s.command = "" }
        if !kind.supportsExploreLinks { s.exploreURL = ""; s.exploreDatasource = ""; s.generatorBaseURL = "" }
        if kind.group != .ci { s.repos = [] }
        if !kind.usesPlanLimit { s.planLimit = PlanUsage.defaultLimit }
        s.refreshSeconds = s.refreshSeconds.map { max(5, $0) }
        s.group = s.group.trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }

    /// Refuses what `normalized()` would have to guess at: an auth method the kind doesn't offer, an
    /// interval under 5 s, a URL that has no host. Also credentials over plain http (`plainHTTPProblem`),
    /// unless `old` is this source already saved with the same server and auth method: a source set up
    /// before the rule can still be switched on and off, renamed or moved in the list.
    public func validate(old: Source? = nil) throws {
        let methods = kind.authMethods
        if !methods.isEmpty, !methods.contains(auth) {
            throw SourceError("\(kind.label) supports " + methods.map(\.label).joined(separator: ", ").lowercased())
        }
        if let seconds = refreshSeconds, seconds < 5 { throw SourceError("the interval must be at least 5 seconds") }
        if kind == .grafana, !AlertmanagerAPI.validDatasourceUID(datasourceUID) {
            throw SourceError("the data source UID may contain only letters, digits, hyphens and underscores")
        }
        if kind.needsURL {
            let url = normalized().url
            if !url.isEmpty, URL(string: url)?.host?.isEmpty != false { throw SourceError("\"\(self.url)\" isn't a URL") }
        }
        if let problem = plainHTTPProblem,
           !(old.map { $0.id == id && $0.auth == auth && !Self.serverChanged($0, self) && $0.plainHTTPProblem != nil } ?? false) {
            throw SourceError(problem)
        }
    }

    /// Why this source's URL can't carry its credentials, or nil. A session from "Sign in with browser"
    /// needs https; any other secret (token, token command, password, API key) may go over plain http only
    /// to this Mac (localhost, 127.0.0.0/8, ::1). The editor shows it as a warning, the CLI refuses.
    public var plainHTTPProblem: String? {
        guard kind.needsURL, !kind.authMethods.isEmpty, auth != .none,
              let url = URL(string: normalized().url), url.host?.isEmpty == false else { return nil }
        let scheme = url.scheme?.lowercased()
        if auth == .browser, scheme != "https" { return "sign in with browser needs an https:// URL" }
        guard scheme == "http", !Self.isLoopback(url.host) else { return nil }
        return "plain http:// would send the credentials unencrypted · use https:// (http:// only for localhost)"
    }

    /// localhost, 127.0.0.0/8 or ::1: traffic that never leaves this Mac.
    static func isLoopback(_ host: String?) -> Bool {
        guard var host = host?.lowercased() else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
    }

    /// `validate()`, then `normalized()`.
    public func validated(old: Source? = nil) throws -> Source {
        try validate(old: old)
        return normalized()
    }

    /// A source just added with "Other Source…" and not filled in yet: reused by the next "Add Source"
    /// and dropped when its editor closes. A kind without a URL (probes, This Mac) is never blank.
    public var isBlank: Bool { kind.needsURL && url.isEmpty && name.isEmpty }

    /// Whether checks read a secret from the Keychain: the kind takes authentication and the method is a
    /// bearer token, a password, an API key or a browser session. Otherwise a stored item is unused and is deleted.
    public var usesStoredSecret: Bool {
        !kind.authMethods.isEmpty && [.bearer, .basic, .apiKey, .browser].contains(auth)
    }
}

/// Why a source can't be saved, in the CLI's terse style.
public struct SourceError: LocalizedError, Equatable, Sendable {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

extension Config {
    /// Appends `source` unless one with its id is already there. Returns whether it was added.
    @discardableResult
    public mutating func add(_ source: Source) -> Bool {
        guard !sources.contains(where: { $0.id == source.id }) else { return false }
        sources.append(source)
        return true
    }
}
