import Foundation

/// `tab.open {kind: "browser", machine: {...}}`: the browser tab's localhost is a machine that an authenticated
/// proxy on this Mac reaches, the Cloud browser of a Cloud v2 chat (cloud-ts apps/cmux-bridge/src/browser.ts runs the
/// proxy; the chat's `_meta["cmux.cloud"].browser` names it). With `everyHost` the tab is the Cloud's browser:
/// every page of it loads through the machine. Without it (a control plane or machine that carries only the
/// machine's own ports) only the tab's loopback pages go there, and every other page loads from this Mac.
public nonisolated struct AgentPaneOpenTabMachine: Equatable, Sendable {
    /// The machine's id at its control plane.
    public var id: String
    /// The name the tab's machine badge shows.
    public var name: String
    /// The proxy's port on 127.0.0.1.
    public var port: UInt16
    public var username: String
    public var password: String
    /// The proxy carries every host of the tab to the machine (`proxy.egress: true`), not only its localhost.
    public var everyHost: Bool

    public init(id: String, name: String, port: UInt16, username: String, password: String, everyHost: Bool = false) {
        self.id = id
        self.name = name
        self.port = port
        self.username = username
        self.password = password
        self.everyHost = everyHost
    }

    /// The page's `machine` param: `{id, name?, proxy: {host: "127.0.0.1", port, username, password, egress?}}`. Nil for
    /// anything else: a proxy on another host, a port out of range, a short secret, an id that is not a plain token.
    public init?(params: [String: Any]?) {
        guard let machine = params?["machine"] as? [String: Any],
              let id = machine["id"] as? String, (1...128).contains(id.utf8.count),
              id.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) }),
              let proxy = machine["proxy"] as? [String: Any], proxy["host"] as? String == "127.0.0.1",
              let number = proxy["port"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.rounded() == number.doubleValue, (1...65535).contains(number.intValue),
              let username = proxy["username"] as? String, (1...128).contains(username.utf8.count),
              let password = proxy["password"] as? String, (32...256).contains(password.utf8.count)
        else { return nil }
        let name = (machine["name"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        self.init(id: id, name: name ?? "Cloud", port: UInt16(number.intValue), username: username, password: password,
                  everyHost: proxy["egress"] as? Bool == true)
    }

    /// The machine a terminal open names (`tab.open {kind: "terminal", machine: {id, name?}}`): its badge name, nil
    /// for anything that names no machine. A terminal reaches its machine by the command it runs, so it carries no
    /// proxy; the name only marks the tab.
    public static func terminalName(params: [String: Any]?) -> String? {
        guard let machine = params?["machine"] as? [String: Any],
              let id = machine["id"] as? String, (1...128).contains(id.utf8.count) else { return nil }
        let name = (machine["name"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        return name ?? "Cloud"
    }

    /// The program a terminal open names for its machine (`machine: {id, argv: [program, argument...]}`): an absolute
    /// path and its arguments, at most 64 of at most 4096 bytes each. Nil for anything else, and for an open that
    /// names no machine; the open then types its `text`.
    public static func terminalProgram(params: [String: Any]?) -> [String]? {
        guard terminalName(params: params) != nil, let machine = params?["machine"] as? [String: Any],
              let argv = machine["argv"] as? [String], (1...64).contains(argv.count), argv[0].hasPrefix("/"),
              argv.allSatisfy({ $0.utf8.count <= 4096 && !$0.unicodeScalars.contains("\u{0}") }) else { return nil }
        return argv
    }
}
