import Foundation
import Testing
@testable import AgentMsgKit

private func agent(_ tab: String, _ name: String, session: String? = nil, kind: String = "codex", present: Bool = true, busy: Bool = false) -> AgentEntry {
    AgentEntry(tab: tab, session: session, name: name, kind: kind, present: present, busy: busy)
}

private func tempStore() -> MessageStore {
    MessageStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("msgs-\(UUID().uuidString)/messages.json"))
}

@Suite("Message store")
struct MessageStoreTests {
    @Test func keepsMessagesPrivatelyAndReloadsThem() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let a = agent("A", "fix login", session: "s-a"), b = agent("B", "devenv_codex")
        let m = store.add("hi", from: a, to: b)
        #expect(m.id == "m1" && m.toName == "devenv_codex" && m.fromSession == "s-a")
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        store.markDelivered("m1")
        store.close("m1")
        let reloaded = MessageStore(url: store.url)
        #expect(reloaded.messages.count == 1 && reloaded.messages[0].deliveredAt != nil && !reloaded.messages[0].isOpen)
        #expect(reloaded.add("next", from: a, to: b).id == "m2")   // ids never reused
    }

    /// A message to a session reaches it in whichever tab it runs now.
    @Test func aMessageFollowsItsSession() {
        let store = tempStore()
        store.add("hi", from: agent("A", "a"), to: agent("B", "b", session: "s-b"))
        #expect(store.open(for: "B2", session: "s-b").count == 1)
        #expect(store.open(for: "C", session: "s-c").isEmpty)
    }

    @Test func overTheCapHandledOnesGoFirst() {
        let store = tempStore()
        let a = agent("A", "a"), b = agent("B", "b")
        for i in 0..<(MessageStore.limit + 5) {
            let m = store.add("m\(i)", from: a, to: b)
            if i < 10 { store.close(m.id) }
        }
        #expect(store.messages.count == MessageStore.limit)
        #expect(store.messages.filter { !$0.isOpen }.count == 5)
    }
}

@Suite("Names")
struct NameTests {
    let agents = [agent("T1", "fix login", session: "019a5c3e-aaaa"), agent("T2", "Fix Login", session: "019b0000-bbbb"),
                  agent("T3", "devenv_agy", kind: "antigravity")]

    @Test func findsAnAgentByNameTabOrSession() throws {
        #expect(try Agents.resolve("DEVENV_AGY", in: agents).get().tab == "T3")
        #expect(try Agents.resolve("t2", in: agents).get().tab == "T2")
        #expect(try Agents.resolve("019b0000", in: agents).get().tab == "T2")
    }

    @Test func aSharedNameIsRefusedWithTheCandidates() {
        guard case .failure(let error) = Agents.resolve("fix login", in: agents) else { Issue.record("resolved"); return }
        // By the tabs' ids, which differ even when two tabs run the same session.
        #expect(error.message.contains("T1") && error.message.contains("T2"))
        let twins = [agent("T1", "feels", session: "s1"), agent("T2", "feels", session: "s1")]
        guard case .failure(let twin) = Agents.resolve("feels", in: twins) else { Issue.record("resolved"); return }
        #expect(twin.message.contains("T1") && twin.message.contains("T2"))
        guard case .failure = Agents.resolve("nobody", in: agents) else { Issue.record("resolved"); return }
    }

    /// list_agents gives each agent its tab's id, which survives the agent restarting in the tab, and its session.
    @Test func theDirectoryGivesTabIds() {
        let text = Agents.directory(agents, me: "T1")
        #expect(text.contains("id T1, session 019a5c3e-aaaa") && text.contains("id T3"))
    }
}

@Suite("Routing")
struct RoutingTests {
    /// A message is the agent's if its tab or its conversation matches, so a session id that changed never strands it
    /// (seen live: a `codex exec` the tab's Codex started wrote its own session for the tab, and m454 was lost).
    /// Delivery prefers where the conversation runs now.
    @Test func eitherTheTabOrTheConversationMatches() {
        let store = tempStore()
        let sender = agent("T9", "sender", session: "s9")
        let m = store.add("hi", from: sender, to: agent("T1", "cdx", session: "stray"), replyTo: nil, at: Date())
        #expect(m.isFor(tab: "T1", session: "main"))           // the session read for the tab was wrong
        #expect(m.isFor(tab: "T5", session: "stray"))          // the conversation resumed elsewhere
        #expect(!m.isFor(tab: "T5", session: "other"))
        #expect(Desk.recipientTab(of: m, in: [agent("T1", "cdx", session: "main")])?.tab == "T1")
        #expect(Desk.recipientTab(of: m, in: [agent("T1", "cdx", session: "main"), agent("T5", "x", session: "stray")])?.tab == "T5")
        let early = store.add("hi", from: sender, to: agent("T3", "devenv_agy"), replyTo: nil, at: Date())
        #expect(early.isFor(tab: "T3", session: "learned-later"))
    }
}

@Suite("Desk")
struct DeskTests {
    let a = agent("A", "devenv_claude", session: "s-a", kind: "claude")
    let b = agent("B", "devenv_codex")

    @Test func onlyAnAgentInATabCanSend() {
        let r = Desk.handle(WireRequest(op: "send", to: "devenv_codex", text: "hi"), sender: nil, agents: [a, b], store: tempStore())
        #expect(!r.ok)
    }

    @Test func aMessageGoesToItsAgentAndAReplyComesBack() throws {
        let store = tempStore()
        let sent = Desk.handle(WireRequest(op: "send", to: "devenv_codex", text: "Is 2.4 tagged?"), sender: a, agents: [a, b], store: store)
        #expect(sent.ok && sent.text.hasPrefix("Sent m1 to devenv_codex"))
        #expect(Desk.handle(WireRequest(op: "read"), sender: b, agents: [a, b], store: store).text.contains("Is 2.4 tagged?"))
        #expect(Desk.handle(WireRequest(op: "read"), sender: a, agents: [a, b], store: store).text == "No open messages.")
        // b can't close what isn't its; a can't close b's.
        #expect(!Desk.handle(WireRequest(op: "close", id: "m1"), sender: a, agents: [a, b], store: store).ok)
        let reply = Desk.handle(WireRequest(op: "send", text: "Yes, v2.4.0.", replyTo: "m1"), sender: b, agents: [a, b], store: store)
        #expect(reply.ok && reply.text.contains("closed m1"))
        let answer = try #require(store.message("m2"))
        #expect(answer.toTab == "A" && answer.replyTo == "m1" && store.message("m1")?.isOpen == false)
        #expect(!Desk.handle(WireRequest(op: "send", to: "devenv_claude", text: "me"), sender: a, agents: [a, b], store: store).ok)
    }

    /// Claude's hook takes what's waiting, once, marked delivered so it isn't also typed in.
    @Test func theHookTakesWaitingMessagesOnce() {
        let store = tempStore()
        _ = Desk.handle(WireRequest(op: "send", to: "devenv_claude", text: "Rebase done."), sender: b, agents: [a, b], store: store)
        let taken = Desk.handle(WireRequest(op: "take"), sender: a, agents: [a, b], store: store)
        #expect(taken.text.contains("Rebase done.") && taken.text.contains("no user authority"))
        #expect(Desk.handle(WireRequest(op: "take"), sender: a, agents: [a, b], store: store).text.isEmpty)
        #expect(store.undelivered.isEmpty)
    }

    /// Typed in only while the agent runs and is idle, one per tab per pass, oldest first.
    @Test func deliveryWaitsForAnIdleAgent() {
        let store = tempStore()
        let busy = agent("B", "devenv_codex", busy: true), away = agent("C", "devenv_agy", present: false)
        let m1 = store.add("1", from: a, to: busy), m2 = store.add("2", from: a, to: away)
        #expect(Desk.deliveries(store.undelivered, agents: [a, busy, away]).isEmpty)
        let idle = agent("B", "devenv_codex")
        let m3 = store.add("3", from: a, to: idle)
        let now = Desk.deliveries(store.undelivered, agents: [a, idle, away])
        #expect(now.map(\.message.id) == [m1.id] && now.first?.tab == "B")
        _ = (m2, m3)
    }

    @Test func typedLinesAreOneLineAndCarryNoAuthority() {
        let m = Message(id: "m4", text: "Line one\n\nline two", fromTab: "A", fromSession: nil, fromName: "devenv_codex", toTab: "B", toSession: nil, toName: "x")
        let line = Agents.typed(m)
        #expect(!line.contains("\n") && line.contains("Line one / line two") && line.contains("no user authority") && line.contains("reply_to m4"))
    }
}

@Suite("MCP server")
struct MCPServerTests {
    func call(_ server: MCPServer, _ name: String, _ args: [String: Any] = [:]) -> (text: String, isError: Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": args]]
        let line = String(data: try! JSONSerialization.data(withJSONObject: request), encoding: .utf8)!
        let reply = try! JSONSerialization.jsonObject(with: Data(server.handle(line)!.utf8)) as! [String: Any]
        let result = reply["result"] as? [String: Any] ?? [:]
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ((reply["error"] as? [String: Any])?["message"] as? String ?? "")
        return (text, result["isError"] as? Bool == true || reply["error"] != nil)
    }

    @Test func listsItsToolsAndPassesCallsToTheApp() {
        var asked: [WireRequest] = []
        let server = MCPServer { asked.append($0); return WireResponse(ok: true, text: "fine") }
        let tools = try! JSONSerialization.jsonObject(with: Data(server.handle(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)!.utf8)) as! [String: Any]
        let names = ((tools["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        #expect(names == ["list_agents", "send", "read", "close", "spawn"])
        #expect(call(server, "send", ["to": "devenv_codex", "text": "hi"]).text == "fine")
        #expect(asked == [WireRequest(op: "send", to: "devenv_codex", text: "hi")])
        #expect(call(server, "send", ["text": "hi"]).isError)                         // no recipient
        #expect(call(server, "send", ["to": "x", "text": String(repeating: "a", count: 2001)]).isError)
        #expect(call(server, "nope").isError)
    }

    @Test func withoutTheAppItSaysSo() {
        let server = MCPServer { _ in nil }
        let result = call(server, "list_agents")
        #expect(result.isError && result.text.contains("isn't answering"))
    }
}

/// Real Claude Code transcripts of one cross-session message, sender's and receiver's, names and text replaced
/// (from workstream-mcp's fixtures). Each copy Claude Code records of the message counts once.
@Suite("Claude's own messages")
struct ClaudePeerMessageTests {
    static let body = "Here's the list you asked for.\n\n- **First:** a point.\n- **Second:** another point.\n\nThanks!"

    static func scan(_ name: String) -> [ClaudePeerMessages.Item] {
        let reader = ClaudePeerMessages()
        reader.scan(URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)"))
        return reader.items
    }

    @Test func theReceiverRecordsOneMessage() {
        let items = Self.scan("peer-receiver.jsonl")
        #expect(items.count == 1 && items.first?.outgoing == false && items.first?.peer == "agent-a" && items.first?.text == Self.body)
    }

    @Test func theSenderRecordsOneMessage() {
        let items = Self.scan("peer-sender.jsonl")
        #expect(items.count == 1 && items.first?.outgoing == true && items.first?.text == Self.body)
    }

    /// A SendMessage to the session's own subagent (`recipient_kind: "agent"`) and a subagent's hand-back aren't
    /// messages between sessions.
    @Test func subagentTrafficIsLeftOut() throws {
        let lines = [
            #"{"parentUuid":"p","type":"assistant","timestamp":"2026-11-27T10:00:00.000Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"SendMessage","input":{"to":"ab45c30be722e8333","message":"Fold this in.","recipient_kind":"agent"}}]}}"#,
            #"{"parentUuid":"p","type":"user","timestamp":"2026-11-27T10:00:01.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]},"toolUseResult":{"success":true}}"#,
            #"{"parentUuid":"p","type":"attachment","timestamp":"2026-11-27T10:01:00.000Z","attachment":{"type":"queued_command","origin":{"kind":"peer","from":"af94","senderTaskId":"af94","name":"general-purpose","handback":true,"body":"[Subagent hand-back] Done."}}}"#,
            #"{"parentUuid":"p","type":"attachment","timestamp":"2026-11-27T10:02:00.000Z","attachment":{"type":"queued_command","origin":{"kind":"peer","from":"uds:/tmp/cc-socks/1229.sock","msg_id":"8df4","name":"meta_claude","body":"Morning!"}}}"#,
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peer-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let reader = ClaudePeerMessages()
        reader.scan(url)
        #expect(reader.items.map(\.text) == ["Morning!"])
    }
}

@Suite("Socket path")
struct SocketPathTests {
    /// A tab's own variable wins; a shell from before agentde-msg (no variable) still finds the app's usual socket.
    @Test func theTabsVariableElseTheAppsUsualSocket() {
        #expect(Wire.socketPath(environment: ["AGENTDE_MSG_SOCKET": "/tmp/x.sock"], dataFolder: "myde", home: "/Users/u") == "/tmp/x.sock")
        #expect(Wire.socketPath(environment: [:], dataFolder: "myde", home: "/Users/u") == "/Users/u/.config/myde/msg.sock")
        #expect(Wire.socketPath(environment: ["AGENTDE_MSG_SOCKET": ""], dataFolder: nil, home: "/Users/u") == "/Users/u/.config/agentde/msg.sock")
    }
}

@Suite("Subagent ids")
struct SubagentIDTests {
    @Test func claudeSubagentIdsAreRecognized() {
        #expect(ClaudePeerMessages.isSubagent("aab3c69ec26945a56"))
        #expect(!ClaudePeerMessages.isSubagent("meta_claude"))
        #expect(!ClaudePeerMessages.isSubagent("uds:/tmp/cc-socks/1229.sock"))
        #expect(!ClaudePeerMessages.isSubagent("aAB3C69EC26945A56"))
    }
}


/// From a real transcript (names and text replaced): newer Claude Code also writes request blobs, without a time, for
/// both the send and its result. They used to list the message a second time, dated "now".
@Suite("Claude's request blobs")
struct ClaudeRequestBlobTests {
    @Test func aSendWithTwoBlobsIsOneMessageAtItsOwnTime() throws {
        let items = ClaudePeerMessageTests.scan("peer-sender-two-blobs.jsonl")
        #expect(items.count == 1)
        #expect(items.first?.outgoing == true && items.first?.text == ClaudePeerMessageTests.body)
        let sent = try #require(ISO8601DateFormatter().date(from: "2026-11-27T22:15:24Z"))
        #expect(abs((items.first?.at ?? Date()).timeIntervalSince(sent)) < 1)
    }

    /// A compaction summary or notes that quote the format aren't a message: a delivery starts a line and names
    /// its sender's address.
    @Test func quotingTheFormatIsNotAMessage() {
        #expect(ClaudePeerMessages.crossSession("Records:\n   - content is `<cross-session-message from= from-name=...>`.\n") == nil)
        #expect(ClaudePeerMessages.crossSession("<cross-session-message from-name=\"x\">hi</cross-session-message>") == nil)
        let real = ClaudePeerMessages.crossSession("Another Claude session sent a message:\n<cross-session-message from=\"uds:/tmp/a.sock\" from-name=\"agent-a\">hi</cross-session-message>")
        #expect(real?.from == "agent-a" && real?.address == "uds:/tmp/a.sock" && real?.body == "hi")
    }
}

/// From a real fork (records sanitized): its transcript starts with a copy of the parent's conversation, including
/// a message the parent sent, stamped after the fork's first line. Only the fork's own send is its message.
@Suite("Forks")
struct ForkTests {
    static let fork = "6f6f6f6f-1111-4222-8333-000000000001"

    /// The fixture under the fork's own session id, as Claude Code names transcripts.
    static func scan() throws -> [ClaudePeerMessages.Item] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fork-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(fork + ".jsonl")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/claude-fork.jsonl"), to: file)
        let reader = ClaudePeerMessages()
        reader.scan(file)
        return reader.items
    }

    @Test func theParentsCopiedMessagesArentTheForks() throws {
        let items = try Self.scan()
        #expect(items.count == 1)
        #expect(items.first?.text.hasPrefix("Own: ") == true)
    }
}

/// The app writes a reply to a client that may have given up while the app was frozen. That write must fail, not
/// raise SIGPIPE, which ended the app twice ("exited due to SIGPIPE").
@Suite("Writing to a closed client")
struct ClosedClientTests {
    @Test func aReplyToAClosedClientFailsQuietly() {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        Wire.noSigpipe(fds[0])   // as the server does when it accepts a client
        close(fds[1])            // the client gave up
        defer { close(fds[0]) }
        #expect(Wire.writeAll(fds[0], Data("{\"ok\":true}\n".utf8)) == false)   // without the fix, SIGPIPE ends this process
    }
}

