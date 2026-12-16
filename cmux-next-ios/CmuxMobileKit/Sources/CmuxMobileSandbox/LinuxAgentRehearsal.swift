#if DEBUG
import Foundation

/// DEBUG only: a stand-in for the model router that answers a fixed plan of tool calls, so a UI test (or a
/// person on a build whose account can't reach the router) can see the agent's real path end to end: the
/// requests the app builds, the tool calls it runs in the real on-device Linux, and the cards it draws.
/// Only the model's words are scripted; every command runs in the guest and its output is the guest's.
/// Launch argument: `-cmux-mobile-ondevice-linux-rehearsal`.
public final class LinuxAgentRehearsal: URLProtocol, @unchecked Sendable {
    public static let launchArgument = "-cmux-mobile-ondevice-linux-rehearsal"

    public static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains(launchArgument) }

    /// A session whose every request is answered by the plan below.
    public static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinuxAgentRehearsal.self]
        return URLSession(configuration: configuration)
    }

    /// The plan: one reply per step; a step is how many tool results the request already carries.
    static func reply(afterToolResults step: Int) -> [String: Any] {
        func tool(_ name: String, _ input: [String: Any]) -> [String: Any] {
            ["type": "tool_use", "id": "toolu_rehearsal_\(step)", "name": name, "input": input]
        }
        let content: [[String: Any]] = switch step {
        case 0: [
            ["type": "text", "text": "I'll look at the machine first."],
            tool("run_command", ["command": "uname -sr; free -m | head -2; ls /"]),
        ]
        case 1: [
            ["type": "text", "text": "Writing a small Lua script."],
            tool("write_file", ["path": "/root/fib.lua", "content": """
            local function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end
            for i = 1, 10 do io.write(fib(i), " ") end
            print()
            """]),
        ]
        case 2: [tool("run_command", ["command": "cd /root && lua fib.lua && ls -l"])]
        default: [
            ["type": "text", "text": "Done. It's Linux 6.8 with about 100 MB of memory. /root/fib.lua prints the first ten Fibonacci numbers: 1 1 2 3 5 8 13 21 34 55."],
        ]
        }
        return ["id": "msg_rehearsal_\(step)", "type": "message", "role": "assistant", "content": content,
                "stop_reason": step < 3 ? "tool_use" : "end_turn"]
    }

    static func toolResults(in body: Data?) -> Int {
        guard let body, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let messages = object["messages"] as? [[String: Any]] else { return 0 }
        return messages.reduce(0) { count, message in
            count + ((message["content"] as? [[String: Any]])?.filter { $0["type"] as? String == "tool_result" }.count ?? 0)
        }
    }

    override public class func canInit(with request: URLRequest) -> Bool { true }
    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override public func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read)
        let data = (try? JSONSerialization.data(withJSONObject: Self.reply(afterToolResults: Self.toolResults(in: body)))) ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["content-type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override public func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
#endif
