import Foundation
import Testing
@testable import AgentMsgKit

private let groups = [
    GroupEntry(id: "G1", name: "agentde", folder: "/code/agentde"),
    GroupEntry(id: "G2", name: "Scratch", folder: "/code"),
    GroupEntry(id: "G3", name: "web", folder: "/code/web"),
    GroupEntry(id: "G4", name: "web", folder: "/other/web"),
]

private func plan(_ request: WireRequest, origin: (group: String, folder: String)? = nil, active: String? = "G2") -> Result<SpawnPlan, Agents.ResolveError> {
    Spawn.plan(request, origin: origin, groups: groups, active: active, folderExists: { _ in true })
}

/// The new-session plan's parts, or a test failure for any other plan.
private func opened(_ request: WireRequest, origin: (group: String, folder: String)? = nil) throws -> (agent: String, group: String, folder: String?, title: String?) {
    guard case .open(let agent, let group, let folder, let title, _) = try plan(request, origin: origin).get() else {
        throw Agents.ResolveError(message: "not a new session")
    }
    return (agent, group, folder, title)
}

@Suite("Spawn")
struct SpawnTests {
    @Test func defaultsToClaudeInTheGroupInView() throws {
        #expect(try plan(WireRequest(op: "spawn")).get() == .open(agent: "claude", group: "G2", folder: nil, title: nil, prompt: nil))
    }

    /// Without a group, the deepest group holding the folder takes it.
    @Test func aFolderPicksItsGroup() throws {
        #expect(try opened(WireRequest(op: "spawn", folder: "/code/agentde/Sources")).group == "G1")
        #expect(try opened(WireRequest(op: "spawn", folder: "/code/agentdex")).group == "G2")
        #expect(try opened(WireRequest(op: "spawn", folder: "/elsewhere")).group == "G2")
    }

    /// An agent's helper opens beside it, unless it names another group.
    @Test func fromATabItOpensBesideIt() throws {
        let origin = (group: "G1", folder: "/code/agentde/.worktrees/fix")
        #expect(try opened(WireRequest(op: "spawn"), origin: origin).folder == "/code/agentde/.worktrees/fix")
        let elsewhere = try opened(WireRequest(op: "spawn", group: "scratch"), origin: origin)
        #expect(elsewhere.group == "G2" && elsewhere.folder == nil)
    }

    /// A resumed session goes back where it ran: only what's given is passed on, never the asking tab's group or
    /// folder, nor a default agent.
    @Test func resumingPassesOnOnlyWhatsGiven() throws {
        let origin = (group: "G1", folder: "/code/agentde")
        #expect(try plan(WireRequest(op: "spawn", text: "ping", session: "s1"), origin: origin).get()
                == .resume(session: "s1", agent: nil, group: nil, folder: nil, prompt: "ping"))
        #expect(try plan(WireRequest(op: "spawn", agent: "codex", group: "G3", folder: "/code/web", session: "t1")).get()
                == .resume(session: "t1", agent: "codex", group: "G3", folder: "/code/web", prompt: nil))
        guard case .failure = plan(WireRequest(op: "spawn", group: "web 2", session: "t1")) else { Issue.record("an unknown group passed"); return }
        guard case .failure(let titled) = plan(WireRequest(op: "spawn", title: "new name", session: "s1")) else { Issue.record("a title passed"); return }
        #expect(titled.message.contains("keeps its own title"))
    }

    @Test func groupsByNameOrIDAndNeverAShareName() {
        #expect((try? opened(WireRequest(op: "spawn", group: "G3")).group) == "G3")
        guard case .failure(let shared) = plan(WireRequest(op: "spawn", group: "WEB")) else { Issue.record("a shared name resolved"); return }
        #expect(shared.message.contains("G3, G4"))
        guard case .failure(let missing) = plan(WireRequest(op: "spawn", group: "nope")) else { Issue.record("no such group resolved"); return }
        #expect(missing.message.contains("agentde, Scratch, web, web"))
    }

    @Test func refusesRelativeOrMissingFoldersAndLongPrompts() {
        if case .success = plan(WireRequest(op: "spawn", folder: "code")) { Issue.record("a relative folder passed") }
        if case .success = Spawn.plan(WireRequest(op: "spawn", folder: "/gone"), origin: nil, groups: groups, active: nil, folderExists: { _ in false }) {
            Issue.record("a missing folder passed")
        }
        let long = String(repeating: "x", count: Spawn.promptLimit + 1)
        if case .success = plan(WireRequest(op: "spawn", text: long)) { Issue.record("an overlong prompt passed") }
        if case .success = Spawn.plan(WireRequest(op: "spawn"), origin: nil, groups: [], active: nil) { Issue.record("no groups, yet a plan") }
    }

    @Test func aTitleIsOneLine() throws {
        #expect(try opened(WireRequest(op: "spawn", title: " fix\nlogin ")).title == "fix login")
    }

    @Test func whoamiIsStableJSON() {
        let me = TabIdentity(tab: "T", group: "G1", groupName: "agentde", folder: "/code/agentde", title: "fix", agent: "claude", session: nil)
        #expect(me.json == #"{"agent":"claude","folder":"/code/agentde","group":"G1","groupName":"agentde","tab":"T","title":"fix"}"#)
    }

    @Test func parsesTheCommandLine() throws {
        let r = try Spawn.request(arguments: ["--agent", "codex", "--folder", "sub/dir", "--title", "t", "--prompt", "-"],
                                  cwd: "/work", stdin: { "from stdin\n" }).get()
        #expect(r == WireRequest(op: "spawn", text: "from stdin\n", agent: "codex", folder: "/work/sub/dir", title: "t"))
        #expect(try Spawn.request(arguments: ["--resume", "s1"], cwd: "/", stdin: { nil }).get().session == "s1")
        #expect(try Spawn.request(arguments: ["--folder", "/abs"], cwd: "/work", stdin: { nil }).get().folder == "/abs")
        if case .success = Spawn.request(arguments: ["--agent"], cwd: "/", stdin: { nil }) { Issue.record("a flag without a value passed") }
        if case .success = Spawn.request(arguments: ["--bogus", "x"], cwd: "/", stdin: { nil }) { Issue.record("an unknown flag passed") }
    }

    /// The MCP tool from an agent keeps a message's limit, since its prompt arrives as a message.
    @Test func theToolMakesASpawnRequest() throws {
        let r = try #require(MCPServer.request("spawn", ["agent": "codex", "prompt": "hi", "title": " "])).get()
        #expect(r == WireRequest(op: "spawn", text: "hi", agent: "codex"))
        #expect(try #require(MCPServer.request("spawn", ["resume": "s1"])).get().session == "s1")
        let long = String(repeating: "x", count: Wire.messageLimit + 1)
        if case .success = MCPServer.request("spawn", ["prompt": long]) { Issue.record("an overlong prompt passed") }
    }

    /// Old binaries' requests and replies still decode.
    @Test func theWireStaysCompatible() throws {
        let old = try JSONDecoder().decode(WireRequest.self, from: Data(#"{"op":"list"}"#.utf8))
        #expect(old == WireRequest(op: "list"))
        let reply = try JSONDecoder().decode(WireResponse.self, from: Data(#"{"ok":true,"text":"x"}"#.utf8))
        #expect(reply.tab == nil)
    }
}
