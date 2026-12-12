import AgentMsgKit
import Foundation

// agentde-msg            the MCP server (stdio), for an agent in one of AgentDE's tabs
// agentde-msg hook       Claude Code's PostToolUse hook: hands over messages waiting for this agent, as context
// agentde-msg spawn …    opens an agent tab or resumes a session, from anywhere (scripts, launchers); prints its tab id
// agentde-msg whoami     the tab it runs in, as JSON: what a script keeps to resume this session later
// All reach the app through its socket (the one a tab names in AGENTDE_MSG_SOCKET, else the app's usual one); the
// app decides who's asking from the caller's process, so outside its tabs only spawn does anything.
setvbuf(stdout, nil, _IOLBF, 0)
let socket = Wire.socketPath()
func ask(_ request: WireRequest) -> WireResponse? { Wire.ask(request, socket: socket) }
func fail(_ message: String, _ status: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(status)
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case nil:
    let server = MCPServer(ask: ask)
    while let line = readLine(strippingNewline: true) {
        if let reply = server.handle(line) { print(reply) }
    }
case "hook":
    _ = FileHandle.standardInput.readDataToEndOfFile()
    if let response = ask(WireRequest(op: "take")), response.ok, !response.text.isEmpty,
       let data = try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": ["hookEventName": "PostToolUse", "additionalContext": response.text]]),
       let json = String(data: data, encoding: .utf8) {
        print(json)
    }
case "spawn":
    let options = Array(arguments.dropFirst())
    if options.contains("--help") || options.contains("-h") { print(Spawn.usage); exit(0) }
    let parsed = Spawn.request(arguments: options, cwd: FileManager.default.currentDirectoryPath) {
        String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8)
    }
    guard case .success(let request) = parsed else {
        if case .failure(let error) = parsed { fail(error.message + "\n\n" + Spawn.usage, 2) }
        exit(2)
    }
    guard let response = ask(request) else { fail("AgentDE isn't running (no answer at \(socket)).", 3) }
    guard response.ok, let tab = response.tab else { fail(response.text, 1) }
    FileHandle.standardError.write(Data((response.text + "\n").utf8))
    print(tab)
case "whoami":
    guard let response = ask(WireRequest(op: "whoami")) else { fail("AgentDE isn't running (no answer at \(socket)).", 3) }
    guard response.ok else { fail(response.text, 1) }
    print(response.text)
case let other:
    fail("usage: agentde-msg [hook | spawn … | whoami] (got \(other ?? ""))", 2)
}
