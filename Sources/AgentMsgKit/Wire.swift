import Foundation

/// What the `agentde-msg` server (in an agent's tab) asks the app over its socket, one JSON line each way. The app
/// works out who's asking from the connection itself (the peer's process, and the tab it runs in), never from
/// anything in the request, so one tab can't speak for another.
public struct WireRequest: Codable, Equatable {
    /// "list", "send", "read", "close", "take" (the hook: open messages not yet handed over, marked delivered),
    /// "spawn" (open a tab, or resume `session` in one; `text` is the prompt to type in), or "whoami" (the asking
    /// tab's ids).
    public var op: String
    public var to: String?
    public var text: String?
    public var replyTo: String?
    public var id: String?
    /// Spawn: the agent's id, the group (name or id), the tab's folder and title, and the session to resume.
    public var agent: String?
    public var group: String?
    public var folder: String?
    public var title: String?
    public var session: String?
    public init(op: String, to: String? = nil, text: String? = nil, replyTo: String? = nil, id: String? = nil,
                agent: String? = nil, group: String? = nil, folder: String? = nil, title: String? = nil, session: String? = nil) {
        self.op = op; self.to = to; self.text = text; self.replyTo = replyTo; self.id = id
        self.agent = agent; self.group = group; self.folder = folder; self.title = title; self.session = session
    }
}

public struct WireResponse: Codable, Equatable {
    public var ok: Bool
    public var text: String
    /// Spawn: the new tab's id.
    public var tab: String?
    public init(ok: Bool, text: String, tab: String? = nil) { self.ok = ok; self.text = text; self.tab = tab }
}

public enum Wire {
    /// The app's socket, named in each tab's environment.
    public static let socketVariable = "AGENTDE_MSG_SOCKET"

    /// The socket to ask: the one the tab names, else the app's usual one (`~/.config/<its data folder>/msg.sock`,
    /// from the app this binary ships in), so tabs whose shell predates agentde-msg reach it too. Who's asking is
    /// still decided by the app, from the caller's process.
    public static func socketPath(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  dataFolder: String? = Bundle.main.object(forInfoDictionaryKey: "AgentDEDataFolder") as? String,
                                  home: String = NSHomeDirectory()) -> String {
        if let named = environment[socketVariable], !named.isEmpty { return named }
        return home + "/.config/" + (dataFolder ?? "agentde") + "/msg.sock"
    }
    public static let messageLimit = 2000

    /// Asks the app once. Nil when there's no app listening (it isn't running, or this isn't one of its tabs).
    public static func ask(_ request: WireRequest, socket path: String, timeout: TimeInterval = 5) -> WireResponse? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        noSigpipe(fd)
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard var address = unixAddress(path) else { return nil }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0, let data = try? JSONEncoder().encode(request) else { return nil }
        guard writeAll(fd, data + Data([0x0A])) else { return nil }
        guard let line = readLine(fd) else { return nil }
        return try? JSONDecoder().decode(WireResponse.self, from: line)
    }

    public static func unixAddress(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (i, byte) in bytes.enumerated() { buffer[i] = byte }
            buffer[bytes.count] = 0
        }
        return address
    }

    /// Makes a write to `fd` after its other end has gone fail with EPIPE instead of raising SIGPIPE. Set it as
    /// soon as the socket exists (macOS ignores it once the peer has closed): a client that gave up while the app
    /// was busy (a frozen main thread) closes its end, and the reply written after killed the whole app (seen twice:
    /// "exited due to SIGPIPE").
    public static func noSigpipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Writes all of `data`; false when the other end has gone.
    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    /// Bytes up to the first newline (at most 1 MB).
    public static func readLine(_ fd: Int32) -> Data? {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while result.count < 1 << 20 {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { return result.isEmpty ? nil : result }
            if let newline = buffer[0..<n].firstIndex(of: 0x0A) {
                result.append(contentsOf: buffer[0..<newline])
                return result
            }
            result.append(contentsOf: buffer[0..<n])
        }
        return nil
    }
}
