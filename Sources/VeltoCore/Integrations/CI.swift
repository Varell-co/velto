import Foundation

/// A watched repository: `owner/repo` or `group/sub/project`, with an optional `@branch`.
public enum CIRepo {
    /// Splits on the last `@`. Nil for an empty path or one without a `/`.
    public static func parse(_ entry: String) -> (path: String, branch: String?)? {
        let text = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        var path = text, branch: String?
        if let at = text.lastIndex(of: "@") {
            path = String(text[..<at]).trimmingCharacters(in: .whitespaces)
            let rest = text[text.index(after: at)...].trimmingCharacters(in: .whitespaces)
            branch = rest.isEmpty ? nil : rest
        }
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty, path.contains("/") else { return nil }
        return (path, branch)
    }

    /// `--remove-repo`: whether the stored `entry` is the repo `argument` names. Paths compare without case;
    /// an argument without a branch matches every branch of that repo, one with a branch only that branch.
    public static func matches(_ entry: String, removing argument: String) -> Bool {
        guard let wanted = parse(argument), let stored = parse(entry) else {
            return entry.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(argument.trimmingCharacters(in: .whitespaces)) == .orderedSame
        }
        guard stored.path.caseInsensitiveCompare(wanted.path) == .orderedSame else { return false }
        guard let branch = wanted.branch else { return true }
        return stored.branch?.caseInsensitiveCompare(branch) == .orderedSame
    }

    /// Whatever was pasted, as `path` or `path@branch`: repo URLs, `.git` clone URLs, SSH remotes, and
    /// links to a workflow or pipeline page. Nil when no repository path is in it.
    public static func normalize(_ pasted: String) -> String? {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        // A branch suffix only counts when what's before it is a repository: "https://user@host/…" has an @ too.
        if let at = text.lastIndex(of: "@"), let path = repoPath(String(text[..<at])) {
            let branch = text[text.index(after: at)...].trimmingCharacters(in: .whitespaces)
            return branch.isEmpty ? path : "\(path)@\(branch)"
        }
        return repoPath(text)
    }

    private static func repoPath(_ text: String) -> String? {
        var host: String?
        var path = text
        if text.hasPrefix("git@") || (text.contains("@") && text.contains(":") && !text.contains("://")) {
            // git@github.com:owner/repo.git
            guard let colon = text.firstIndex(of: ":") else { return nil }
            host = String(text[..<colon]).split(separator: "@").last.map(String.init)
            path = String(text[text.index(after: colon)...])
        } else if text.contains("://") {
            guard let url = URL(string: text), let urlHost = url.host else { return nil }
            host = urlHost
            path = url.path
        }
        if let marker = path.range(of: "/-/") { path = String(path[..<marker.lowerBound]) }
        var parts = path.split(separator: "/").map(String.init)
        if let last = parts.last, last.hasSuffix(".git") { parts[parts.count - 1] = String(last.dropLast(4)) }
        if host?.contains("github") == true { parts = Array(parts.prefix(2)) } // /owner/repo/actions/… is still owner/repo
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && !$0.contains(" ") }) else { return nil }
        return parts.joined(separator: "/")
    }

    /// Percent-encodes a path segment or query value, `/` included (`group%2Fsub%2Fproj`).
    public static func encode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// A repository offered by "Add from your repositories".
public struct RepoChoice: Sendable, Hashable, Identifiable {
    public var path: String
    public var activity: Date?
    public var id: String { path }
    public init(path: String, activity: Date?) { self.path = path; self.activity = activity }
}

/// CI kinds that can list the user's recent repositories.
public protocol RepoHost: Integration {
    func repositories(_ source: Source, credentials: Credentials) async throws -> [RepoChoice]
}

/// Default branches and confirmed pinned branches, cached per source and repo for one hour.
public actor DefaultBranchCache {
    public static let shared = DefaultBranchCache()
    private struct Key: Hashable {
        let sourceID: UUID
        let url: String
        let path: String
        let pinned: String?
    }
    private var branches: [Key: (branch: String, expires: Date)] = [:]

    func branch(source: Source, path: String, pinned: String? = nil, now: Date = Date(),
                fetch: () async throws -> String) async throws -> String {
        let key = Key(sourceID: source.id, url: URLText.trimmed(source.url), path: path, pinned: pinned)
        if let known = branches[key], known.expires > now { return known.branch }
        let fetched = try await fetch()
        branches[key] = (fetched, now.addingTimeInterval(3600))
        return fetched
    }

    /// Called when a source's URL or token changes.
    public func clear(_ sourceID: UUID) {
        branches = branches.filter { $0.key.sourceID != sourceID }
    }
}

enum CI {
    struct MissingBranch: LocalizedError {
        let branch: String
        var errorDescription: String? { "Branch not found: \(branch)" }
    }

    static func branch(source: Source, path: String, pinned: String?, repoURL: String, branchPath: String,
                       get: @Sendable (String) async throws -> Data,
                       defaultBranch: (Data) throws -> String) async throws -> String {
        try await DefaultBranchCache.shared.branch(source: source, path: path, pinned: pinned) {
            guard let pinned else { return try defaultBranch(await get(repoURL)) }
            do { _ = try await get(repoURL + branchPath + CIRepo.encode(pinned)) }
            catch FetchError.http(404) { throw MissingBranch(branch: pinned) }
            return pinned
        }
    }

    /// Repo-specific failures become unknown checks. A common request failure takes the source offline.
    static func collect(_ source: Source, check: @escaping @Sendable (_ path: String, _ branch: String?) async throws -> [Alert]) async throws -> SourceResult {
        let repos = source.repos.compactMap(CIRepo.parse)
        let results = await withTaskGroup(of: (Int, Result<[Alert], Error>).self) { group in
            for (index, repo) in repos.enumerated() {
                group.addTask {
                    do { return (index, .success(try await check(repo.path, repo.branch))) }
                    catch { return (index, .failure(error)) }
                }
            }
            var all: [(Int, Result<[Alert], Error>)] = []
            for await result in group { all.append(result) }
            return all.sorted { $0.0 < $1.0 }.map(\.1)
        }
        let errors = results.compactMap { result -> FetchError? in
            guard case .failure(let error) = result, !(error is MissingBranch) else { return nil }
            return error as? FetchError ?? .transport(error.localizedDescription)
        }
        let retryUntil = errors.compactMap(\.retryUntil).max()
        if errors.count == repos.count, let first = errors.first {
            if let retryUntil, errors.allSatisfy({ $0.retryUntil != nil }) {
                throw FetchError.rateLimited(until: retryUntil)
            }
            if errors.allSatisfy({ $0 == first }) { throw first }
        }
        var alerts: [Alert] = []
        var checks: [Check] = []
        for (repo, result) in zip(repos, results) {
            switch result {
            case .success(let found): alerts += found
            case .failure(let error):
                let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                let target = repo.branch.map { "\(repo.path)@\($0)" } ?? repo.path
                checks.append(Check(id: "ci:\(target)", name: target, display: "error", state: .unknown, message: "\(target): \(text)"))
            }
        }
        var result = SourceResult(alerts: alerts.sorted(by: AlertParser.order), checks: checks)
        result.retryUntil = retryUntil
        return result
    }

    /// The first line of a commit message.
    static func firstLine(_ text: String?) -> String? {
        text?.split(whereSeparator: \.isNewline).first.map { String($0.prefix(120)) }
    }
}
