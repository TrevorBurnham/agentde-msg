import Foundation

/// A sidebar group, as a spawned tab's destination.
public struct GroupEntry: Equatable, Sendable {
    public var id: String
    public var name: String
    public var folder: String
    public init(id: String, name: String, folder: String) { self.id = id; self.name = name; self.folder = folder }
}

/// The tab a spawn request asks for, resolved against the app's groups.
public enum SpawnPlan: Equatable, Sendable {
    /// A new session. A nil folder is the group's.
    case open(agent: String, group: String, folder: String?, title: String?, prompt: String?)
    /// An existing session: the app fills in what isn't given from where it last ran (`AgentDEHost.resumeSession`).
    case resume(session: String, agent: String?, group: String?, folder: String?, prompt: String?)

    public var prompt: String? {
        switch self {
        case .open(_, _, _, _, let prompt), .resume(_, _, _, _, let prompt): prompt
        }
    }
}

/// Opening agent tabs from outside the app (`agentde-msg spawn`) or from another agent (the `spawn` tool). Pure,
/// so it's tested without an app.
public enum Spawn {
    public static let defaultAgent = "claude"
    /// A first prompt is pasted into the agent's input, so it can be longer than a message.
    public static let promptLimit = 10_000

    /// Where a new session's tab goes: the group named, else the asking tab's (in its folder), else the deepest
    /// group whose folder holds `folder`, else the group you're looking at (`active`). `origin` is the asking
    /// tab's group and folder; nil from outside the app's tabs. A resumed session goes back where it ran unless
    /// told otherwise, so only what's given is passed on.
    public static func plan(_ request: WireRequest, origin: (group: String, folder: String)?, groups: [GroupEntry],
                            active: String?, folderExists: (String) -> Bool = Spawn.isDirectory) -> Result<SpawnPlan, Agents.ResolveError> {
        func fail(_ message: String) -> Result<SpawnPlan, Agents.ResolveError> { .failure(Agents.ResolveError(message: message)) }
        var folder = trimmed(request.folder).map { ($0 as NSString).standardizingPath }
        if let folder {
            guard folder.hasPrefix("/") else { return fail("`folder` must be an absolute path (got \(folder)).") }
            guard folderExists(folder) else { return fail("There's no folder at \(folder).") }
        }
        let prompt = trimmed(request.text)
        if let prompt, prompt.count > promptLimit {
            return fail("The prompt is \(prompt.count) characters; the limit is \(promptLimit).")
        }
        var named: GroupEntry?
        if let name = trimmed(request.group) {
            switch resolveGroup(name, in: groups) {
            case .success(let found): named = found
            case .failure(let error): return .failure(error)
            }
        }
        if let session = trimmed(request.session) {
            // The session keeps the name it has.
            guard trimmed(request.title) == nil else { return fail("A resumed session keeps its own title; leave out `title`.") }
            return .success(.resume(session: session, agent: trimmed(request.agent), group: named?.id, folder: folder, prompt: prompt))
        }
        guard let group = named
                ?? origin.flatMap({ o in groups.first { $0.id == o.group } })
                ?? folder.flatMap({ containing($0, in: groups) })
                ?? active.flatMap({ a in groups.first { $0.id == a } })
                ?? groups.first else {
            return fail("AgentDE has no groups to open a tab in.")
        }
        // An agent spawning a helper usually wants it beside itself (its worktree, say), not at the group's root.
        if folder == nil, let origin, origin.group == group.id { folder = origin.folder }
        let title = trimmed(request.title)?.split(whereSeparator: \.isNewline).joined(separator: " ")
        return .success(.open(agent: trimmed(request.agent) ?? defaultAgent, group: group.id, folder: folder, title: title, prompt: prompt))
    }

    /// A group by id or name (ignoring case); a name two groups share is refused, as `Agents.resolve` does.
    public static func resolveGroup(_ name: String, in groups: [GroupEntry]) -> Result<GroupEntry, Agents.ResolveError> {
        if let byID = groups.first(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame }) { return .success(byID) }
        let named = groups.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if named.count == 1 { return .success(named[0]) }
        if named.count > 1 {
            return .failure(Agents.ResolveError(message: "More than one group is called \(name): "
                + named.map(\.id).joined(separator: ", ") + ". Pass one of these ids."))
        }
        return .failure(Agents.ResolveError(message: "No group is called \(name). Groups: "
            + groups.map(\.name).joined(separator: ", ") + "."))
    }

    /// The group whose folder is `folder` or holds it most closely.
    static func containing(_ folder: String, in groups: [GroupEntry]) -> GroupEntry? {
        groups.filter { g in
            let root = (g.folder as NSString).standardizingPath
            return folder == root || folder.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }.max { $0.folder.count < $1.folder.count }
    }

    public static func isDirectory(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    public static let usage = """
    usage: agentde-msg spawn [--resume SESSION] [--agent ID] [--group NAME|ID] [--folder PATH] [--title TITLE] [--prompt TEXT|-]
      Opens an agent tab in the running AgentDE and prints its tab id.
      --resume  an agent session to resume (Claude's session id, Codex's thread id…), from `agentde-msg whoami`; a
                session already open in a tab gets the prompt there. It goes back to the group it ran in, and
                Recent knows its agent and folder; pass them for a session it doesn't know
      --agent   claude (default), codex, antigravity, or an added agent's id
      --group   a sidebar group, by name or id (default: the deepest group holding --folder, else the one in view)
      --folder  the tab's folder (default: the group's); relative paths are from here
      --title   the tab's title (and Claude's session name); not for --resume
      --prompt  typed into the agent once it's ready; - reads it from stdin

    usage: agentde-msg whoami
      Prints, as JSON, the AgentDE tab it runs in: its id, group, folder, title, agent and session.
    """

    /// `agentde-msg spawn`'s arguments as a request. Relative folders are resolved against `cwd`, since the app's
    /// own working folder is no help.
    public static func request(arguments: [String], cwd: String, stdin: () -> String?) -> Result<WireRequest, Agents.ResolveError> {
        func fail(_ message: String) -> Result<WireRequest, Agents.ResolveError> { .failure(Agents.ResolveError(message: message)) }
        var request = WireRequest(op: "spawn")
        var rest = arguments[...]
        while let flag = rest.popFirst() {
            guard let value = rest.popFirst() else { return fail("\(flag) needs a value.") }
            switch flag {
            case "--resume": request.session = value
            case "--agent": request.agent = value
            case "--group": request.group = value
            case "--title": request.title = value
            case "--folder":
                let expanded = (value as NSString).expandingTildeInPath
                request.folder = expanded.hasPrefix("/") ? expanded : (cwd as NSString).appendingPathComponent(expanded)
            case "--prompt":
                guard value == "-" else { request.text = value; continue }
                guard let read = stdin() else { return fail("--prompt - found nothing on stdin.") }
                request.text = read
            default: return fail("Unknown option \(flag).")
            }
        }
        return .success(request)
    }
}

/// `whoami`'s answer: the asking tab, for a script to keep and hand back to `spawn --resume` later. The session
/// outlives the tab; the tab id doesn't.
public struct TabIdentity: Codable, Equatable, Sendable {
    public var tab: String
    public var group: String
    public var groupName: String
    public var folder: String
    public var title: String
    public var agent: String?
    /// Nil until AgentDE learns it from the agent.
    public var session: String?
    public init(tab: String, group: String, groupName: String, folder: String, title: String, agent: String?, session: String?) {
        self.tab = tab; self.group = group; self.groupName = groupName; self.folder = folder; self.title = title
        self.agent = agent; self.session = session
    }

    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
