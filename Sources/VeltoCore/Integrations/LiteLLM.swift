import Foundation

/// A LiteLLM proxy virtual key's budget from `/key/info`: spend against `max_budget` as one bar, with the
/// same warn/crit setting as the plan sources. Without a `key` parameter the proxy answers for the key
/// in the Authorization header, so a plain virtual key is enough.
public struct LiteLLM: Integration {
    public init() {}
    public var kind: SourceKind { .litellm }
    public var label: String { "LiteLLM key budget" }
    public var group: IntegrationGroup { .local }
    public var urlPrompt: String { "https://litellm.example.com" }
    public var checksOnly: Bool { true }
    public var authMethods: [AuthMethod] { [.bearer, .command] }

    public func endpoint(for source: Source) -> URL? { source.baseURL.flatMap { URL(string: $0 + "/key/info") } }

    public func normalize(_ url: String) -> String {
        let text = URLText.withScheme(URLText.dropQueryAndFragment(url))
        guard var parts = URLComponents(string: text), parts.host != nil else { return text }
        let path = parts.percentEncodedPath + "/"
        let markers = ["/key/", "/v1/", "/ui/"]
        guard let start = markers.compactMap({ path.range(of: $0)?.lowerBound }).min() else { return text }
        parts.percentEncodedPath = String(path[..<start])
        return parts.string ?? text
    }

    /// aictx (an AI-tool context switcher) keeps a LiteLLM endpoint and key per context, usually one per
    /// project. Offers every context with an endpoint, the active one first, each pinned by name: following
    /// "current" would silently swap keys, and budgets, on a switch. Reads only the masked `aictx show`;
    /// the stored token command is the one that reveals the key.
    public func suggestions() async -> [Suggestion] {
        let aictx = Self.aictxCommand()
        guard let list = try? await Shell.run([aictx + " list"], loginShell: true, timeout: 3) else { return [] }
        let contexts = Self.aictxContexts(list)
        let found = await withTaskGroup(of: (Int, Suggestion?).self) { group in
            for (index, context) in contexts.enumerated() {
                group.addTask {
                    guard let shown = try? await Shell.run([aictx + " show " + ClaudeStatusLine.shellQuote(context.name)], loginShell: true, timeout: 3),
                          let endpoint = Self.aictxField("endpoint", in: shown) else { return (index, nil) }
                    let source = Source(name: "LiteLLM (\(context.name))", kind: .litellm, url: normalize(endpoint), auth: .command,
                                        tokenCommand: Self.aictxTokenCommand(context: context.name, aictx: aictx))
                    return (index, Suggestion(source: source, detail: context.active ? "active" : nil, group: "LiteLLM from aictx"))
                }
            }
            var results: [(Int, Suggestion?)] = []
            for await result in group { results.append(result) }
            return results
        }
        return found.sorted { $0.0 < $1.0 }.compactMap(\.1)
    }

    /// Context names from `aictx list`, the active one (marked `*`) first, otherwise in list order.
    static func aictxContexts(_ list: String) -> [(name: String, active: Bool)] {
        let contexts = list.split(separator: "\n").compactMap { line -> (name: String, active: Bool)? in
            let text = line.trimmingCharacters(in: .whitespaces)
            let active = text.hasPrefix("* ")
            let name = (active ? String(text.dropFirst(2)) : text).trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : (name, active)
        }
        return contexts.filter(\.active) + contexts.filter { !$0.active }
    }

    /// aictx by full path when it sits in a usual install folder: a login shell reads `.zprofile` but not
    /// `.zshrc`, where `~/.local/bin` is often added to PATH, so a bare `aictx` is "not found" from the app.
    static func aictxCommand(home: String = NSHomeDirectory(), isExecutable: (String) -> Bool = FileManager.default.isExecutableFile) -> String {
        let folders = [home + "/.local/bin", home + "/go/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        return folders.map { $0 + "/aictx" }.first(where: isExecutable).map(ClaudeStatusLine.shellQuote) ?? "aictx"
    }

    /// Prints only the key: `--reveal` shows it in full, sed keeps the `apiKey:` value, tr drops YAML quotes.
    public static func aictxTokenCommand(context: String, aictx: String = "aictx") -> String {
        "\(aictx) show \(ClaudeStatusLine.shellQuote(context)) --reveal | sed -n 's/^ *apiKey: *//p' | tr -d \"'\\\"\""
    }

    /// A `key: value` line from aictx's YAML-style `show` output.
    static func aictxField(_ key: String, in text: String) -> String? {
        text.split(separator: "\n").lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix(key + ":") }
            .map { String($0.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces) }
            .flatMap(\.nonEmpty)
    }

    public func fetch(_ source: Source, credentials: Credentials) async throws -> SourceResult {
        let data = try await fetchEndpoint(for: source, credentials: credentials)
        return SourceResult(checks: [try Self.parse(data, settings: source.planLimit)])
    }

    private struct Response: Decodable {
        struct Info: Decodable {
            let key_alias: String?
            let spend: Double?
            let max_budget: Double?
            let budget_reset_at: String?
        }
        let info: Info
    }

    /// `spend` as a share of `max_budget`. A key without a budget (missing or not above 0) has nothing to
    /// run out of: it is "no budget", not 0 %.
    public static func parse(_ data: Data, settings: MetricSetting) throws -> Check {
        guard let info = try? JSONDecoder().decode(Response.self, from: data).info else { throw FetchError.unexpectedResponse }
        let name = info.key_alias?.nonEmpty ?? "Key budget"
        let spend = info.spend ?? 0
        guard let budget = info.max_budget, budget > 0 else {
            return Check(id: "litellm.budget", name: name, display: "no budget", state: .unknown,
                         message: "spent \(dollars(spend)) · the key has no max_budget")
        }
        let used = spend / budget * 100
        return Check(id: "litellm.budget", name: name, value: used.isFinite ? used : nil,
                     display: "\(PinnedQuery.Unit.whole(used)) % · \(dollars(spend)) / \(dollars(budget))",
                     state: settings.enabled ? settings.state(used, badWhen: .above) : .ok, gauge: min(1, max(0, used / 100)),
                     resetsAt: info.budget_reset_at.flatMap(AlertParser.parseDate))
    }

    static func dollars(_ value: Double) -> String { "$" + String(format: "%.2f", value) }
}
