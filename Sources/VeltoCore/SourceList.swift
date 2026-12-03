import Foundation

/// The Sources page as rows: LiteLLM keys on one proxy fold into one group, so a key per project doesn't
/// turn the list into eight near-identical rows. Everything else stays one row per source, in config order;
/// a group sits where its first key is.
public enum SourceListEntry: Identifiable, Equatable, Sendable {
    case single(Source)
    case group(id: String, title: String, host: String, sources: [Source])

    public var id: String {
        switch self {
        case .single(let source): source.id.uuidString
        case .group(let id, _, _, _): id
        }
    }

    public static func entries(_ sources: [Source]) -> [SourceListEntry] {
        func key(_ source: Source) -> String? {
            source.kind == .litellm ? "litellm:" + source.kind.integration.normalize(source.url).lowercased() : nil
        }
        var members: [String: [Source]] = [:]
        for source in sources { if let key = key(source) { members[key, default: []].append(source) } }
        var placed = Set<String>()
        return sources.compactMap { source in
            guard let key = key(source), let group = members[key], group.count > 1 else { return .single(source) }
            guard placed.insert(key).inserted else { return nil }
            return .group(id: key, title: "LiteLLM keys", host: URL(string: source.url)?.host ?? source.url, sources: group)
        }
    }
}

extension SourceState {
    /// The state a group shows: the worst of its members. Off and unchecked rank last, so one key switched
    /// off doesn't grey out a group whose other keys are fine.
    public static func worst(_ states: [SourceState]) -> SourceState? {
        func rank(_ state: SourceState) -> Int {
            switch state.tone {
            case .critical: 0
            case .warning: 1
            case .info: 2
            case .success: 3
            case .muted: 4
            }
        }
        return states.min { rank($0) < rank($1) }
    }
}
