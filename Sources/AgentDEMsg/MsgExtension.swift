import AgentDEKit
import AgentMsgKit
import Foundation
import SwiftUI

/// agentde-msg in AgentDE: messages between the agents in its tabs, whatever agent they run. Each tab gets the
/// socket's path (`AGENTDE_MSG_SOCKET`) for the `agentde-msg` MCP server and hook; the app keeps the messages,
/// hands them to Claude mid-turn through its hook, types them into an idle agent's chat otherwise, and shows them
/// in the side panel's Messages tab.
public final class MsgExtension: AgentDEExtension {
    public let id = "msg"
    public let name = "Messages"
    let model = MsgModel()

    public init() {}

    public func start(host: AgentDEHost) { model.start(host: host) }
    public func stop() { model.stop() }

    public func launchEnvironment(for tab: TabInfo) -> [String: String] {
        guard let path = model.socketPath else { return [:] }
        return [Wire.socketVariable: path]
    }

    public func agentWentIdle(_ tab: TabInfo) { model.deliver() }
    public func agentSessionsChanged() { model.deliver() }

    public func sidePanelTabs(for tab: TabInfo) -> [SidePanelTab] {
        guard tab.isAgent else { return [] }
        return [SidePanelTab(id: "messages", title: "Messages", symbol: "bubble.left.and.bubble.right",
                             view: AnyView(MessagesPanel(tab: tab).environment(model)), trailing: true)]
    }
}

@Observable
final class MsgModel {
    @ObservationIgnored weak var host: AgentDEHost?
    @ObservationIgnored private var server: SocketServer?
    @ObservationIgnored private(set) var store: MessageStore?
    @ObservationIgnored private var retry: DispatchWorkItem?
    /// Prompts from outside the app's tabs (`spawn --prompt`), typed as they are once the tab's agent is running
    /// and idle. Not saved: one still waiting when the app quits is dropped, as is one whose agent hasn't started
    /// within `promptWait`.
    @ObservationIgnored private var pendingPrompts: [UUID: (text: String, since: Date)] = [:]
    static let promptWait: TimeInterval = 120
    /// Bumped when messages change, so views refresh.
    private(set) var version = 0
    private(set) var socketPath: String?
    /// Claude's own cross-session messages, per session, read from its transcript.
    @ObservationIgnored private var peers: [String: ClaudePeerMessages] = [:]
    /// Each Claude session's transcript, once found.
    @ObservationIgnored private var transcripts: [String: URL] = [:]
    @ObservationIgnored private let peerQueue = DispatchQueue(label: "agentde.msg.peers", qos: .utility)
    private(set) var peerItems: [String: [ClaudePeerMessages.Item]] = [:]

    /// Where the socket and messages live: beside the state file for a test instance (`AGENTDE_STATE`), else the
    /// app's config folder.
    static func folder(config: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let state = environment["AGENTDE_STATE"], !state.isEmpty {
            return URL(fileURLWithPath: (state as NSString).expandingTildeInPath).deletingLastPathComponent()
        }
        return config
    }

    func start(host: AgentDEHost) {
        self.host = host
        let folder = Self.folder(config: host.configDirectory)
        store = MessageStore(url: folder.appendingPathComponent("messages.json"))
        let path = folder.appendingPathComponent("msg.sock").path
        let server = SocketServer(path: path) { [weak self] pid, request in
            self?.handle(pid: pid, request) ?? WireResponse(ok: false, text: "AgentDE is closing.")
        }
        if server.start() {
            self.server = server
            socketPath = path
        } else {
            DebugLog.log("agentde-msg: couldn't open its socket at \(path)", "msg")
        }
        deliver()
    }

    func stop() {
        retry?.cancel()
        retry = nil
        server?.stop()
        server = nil
    }

    /// The agents open in tabs, as agentde-msg names them.
    var agents: [AgentEntry] {
        (host?.allTabs ?? []).filter(\.isAgent).map(Self.entry)
    }

    static func entry(_ tab: TabInfo) -> AgentEntry {
        AgentEntry(tab: tab.id.uuidString, session: tab.agentSession, name: tab.title,
                   kind: tab.agentID ?? (tab.agentSession != nil ? "claude" : "shell"),
                   present: tab.agentPresent, busy: tab.state == .working || tab.state == .needsYou)
    }

    func handle(pid: pid_t, _ request: WireRequest) -> WireResponse {
        guard let store else { return WireResponse(ok: false, text: "AgentDE's messages aren't ready yet.") }
        let asking = host?.tab(owningProcess: pid).flatMap { id in host?.tabInfo(id) }
        // The one request from outside the app's tabs: opening a tab speaks for no agent. The socket is yours
        // alone (0600), so it's your own scripts asking.
        if request.op == "spawn" { return spawn(request, from: asking, store: store) }
        if request.op == "whoami" { return whoami(asking) }
        let response = Desk.handle(request, sender: asking.map(Self.entry), agents: agents, store: store)
        if request.op != "list" { changed() }
        if request.op == "send", response.ok { deliver() }
        return response
    }

    private func changed() { version += 1 }

    /// Opens the tab, or resumes a session (one already open is just found). A prompt from another agent is a
    /// message from it, delivered like any other (so the agent knows it carries no user authority, and answers
    /// it); one from outside is typed in as it is.
    private func spawn(_ request: WireRequest, from asking: TabInfo?, store: MessageStore) -> WireResponse {
        guard let host else { return WireResponse(ok: false, text: "AgentDE is closing.") }
        let groups = host.allGroups.map { GroupEntry(id: $0.id.uuidString, name: $0.name, folder: $0.folder) }
        let active = host.activeTabID.flatMap(host.tabInfo)?.groupID.uuidString
        let plan: SpawnPlan
        switch Spawn.plan(request, origin: asking.map { ($0.groupID.uuidString, $0.folder) }, groups: groups, active: active) {
        case .success(let found): plan = found
        case .failure(let error): return WireResponse(ok: false, text: error.message)
        }
        let id: UUID, done: String
        switch plan {
        case .open(let agent, let group, let folder, let title, _):
            guard let group = UUID(uuidString: group), let opened = host.openTab(agent: agent, in: group, folder: folder, title: title) else {
                return WireResponse(ok: false, text: "AgentDE couldn't open a \(agent) tab.")
            }
            (id, done) = (opened, "Opened")
        case .resume(let session, let agent, let group, let folder, _):
            if let open = host.allTabs.first(where: { $0.agentSession == session }) {
                guard open.id != asking?.id else { return WireResponse(ok: false, text: "That's you.") }
                (id, done) = (open.id, "Found")
            } else {
                switch host.resumeSession(session, agent: agent, in: group.flatMap(UUID.init(uuidString:)), folder: folder) {
                case .success(let resumed): (id, done) = (resumed, "Resumed")
                case .failure(let error): return WireResponse(ok: false, text: error.message)
                }
            }
        }
        let tab = host.tabInfo(id)
        let name = tab?.title ?? id.uuidString
        DebugLog.log("agentde-msg: \(done.lowercased()) tab \(id.uuidString.prefix(8))"
                     + (asking.map { " for tab \($0.id.uuidString.prefix(8))" } ?? " from outside"), "msg")
        if let prompt = plan.prompt {
            if let asking {
                var session: String?
                if case .resume(let resumed, _, _, _, _) = plan { session = resumed }
                // To the session as well as the tab, so it follows the session wherever it runs.
                let recipient = AgentEntry(tab: id.uuidString, session: session ?? tab?.agentSession, name: name,
                                           kind: tab?.agentID ?? "", present: false, busy: false)
                store.add(prompt, from: Self.entry(asking), to: recipient)
                changed()
            } else {
                pendingPrompts[id] = (prompt, Date())
            }
            deliver()
        }
        let groupName = tab.flatMap { t in groups.first { $0.id == t.groupID.uuidString } }?.name ?? "its group"
        return WireResponse(ok: true, text: "\(done) \(name) in \(groupName), id \(id.uuidString).", tab: id.uuidString)
    }

    private func whoami(_ asking: TabInfo?) -> WireResponse {
        guard let tab = asking else { return WireResponse(ok: false, text: "This isn't running in one of AgentDE's tabs.") }
        let group = host?.allGroups.first { $0.id == tab.groupID }
        let identity = TabIdentity(tab: tab.id.uuidString, group: tab.groupID.uuidString, groupName: group?.name ?? "",
                                   folder: tab.folder, title: tab.title, agent: tab.agentID, session: tab.agentSession)
        return WireResponse(ok: true, text: identity.json, tab: tab.id.uuidString)
    }

    /// Types each waiting message into its recipient's chat when that agent is idle, through the app's guarded
    /// typing (never over a draft, a prompt, or while you're typing there); what's held back is tried again soon.
    func deliver() {
        guard let store, let host else { return }
        let agents = self.agents
        for (id, prompt) in pendingPrompts {
            let entry = host.tabInfo(id).map(Self.entry)
            // Closed before its agent was ready, or an agent that never started. A busy one is waited for.
            if entry == nil || (entry?.present == false && Date().timeIntervalSince(prompt.since) > Self.promptWait) {
                DebugLog.log("agentde-msg: dropped the prompt for tab \(id.uuidString.prefix(8))", "msg")
                pendingPrompts[id] = nil
                continue
            }
            guard let entry, entry.present, !entry.busy, host.type(prompt.text + "\r", into: id) else { continue }
            pendingPrompts[id] = nil
            DebugLog.log("agentde-msg: prompt typed into tab \(id.uuidString.prefix(8))", "msg")
        }
        for (message, tab) in Desk.deliveries(store.undelivered, agents: agents) {
            guard let id = UUID(uuidString: tab), host.type(Agents.typed(message) + "\r", into: id) else { continue }
            store.markDelivered(message.id)
            DebugLog.log("agentde-msg: \(message.id) typed into tab \(tab.prefix(8))", "msg")
            changed()
        }
        retry?.cancel()
        // Only messages whose agent is running can be delivered; the rest wait for it to come back. A spawned tab's
        // agent may not be running yet, so its prompt keeps the retry going until it's typed or dropped.
        guard !pendingPrompts.isEmpty
                || store.undelivered.contains(where: { Desk.recipientTab(of: $0, in: agents)?.present == true }) else { return }
        let work = DispatchWorkItem { [weak self] in self?.deliver() }
        retry = work
        // A new or resumed agent never reports going idle (its state goes from none to working), so a waiting
        // prompt is checked every 2 s, and only while one waits.
        DispatchQueue.main.asyncAfter(deadline: .now() + (pendingPrompts.isEmpty ? 10 : 2), execute: work)
    }

    /// Reads what's new in a Claude session's transcript, off the main thread.
    func refreshPeers(session: String) {
        let reader = peers[session] ?? ClaudePeerMessages()
        let known = transcripts[session]
        peerQueue.async { [weak self] in
            guard let self else { return }
            let url = known ?? ClaudePeerMessages.transcript(session: session)
            if let url { reader.scan(url) }
            let items = reader.items
            DispatchQueue.main.async {
                self.peers[session] = reader
                if let url { self.transcripts[session] = url }
                if self.peerItems[session] != items { self.peerItems[session] = items }
            }
        }
    }
}
