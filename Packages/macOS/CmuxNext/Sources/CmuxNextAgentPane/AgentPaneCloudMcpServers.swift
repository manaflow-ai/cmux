public import Foundation

/// `cloudMachine.mcpServers`: the MCP servers a Cloud chat may get, for the composer's Cloud options
/// (webviews `cloudOptions/McpSection.tsx`). cmux's own hosted tools (`cmux-hosted`, acpmux
/// `hosted_mcp.rs`) and each remote MCP server the account connected (cmux platform
/// `/v1/mcp-servers`, the bundled `cmux mcp-servers catalog --json`). The chosen ids reach the chat
/// as the session env `CMUX_HOSTED_MCP_SERVERS` (acpmux `hosted_mcp_select.rs`).
public nonisolated struct AgentPaneCloudMcpServers: Equatable, Sendable {
    /// One connected server as the composer lists it. Never a key or a secret.
    public nonisolated struct Server: Equatable, Sendable {
        /// The platform's connection id: the token the chat's choice names.
        public var id: String
        public var name: String
        public var title: String
        /// `me` or `team`; nil when the catalog does not say.
        public var owner: String?
        public var tools: Int?
        public init(id: String, name: String, title: String, owner: String? = nil, tools: Int? = nil) {
            (self.id, self.name, self.title, self.owner, self.tools) = (id, name, title, owner, tools)
        }

        var reply: [String: Any] {
            var row: [String: Any] = ["id": id, "name": name, "title": title]
            if let owner { row["owner"] = owner }
            if let tools { row["tools"] = tools }
            return row
        }
    }

    /// The token for cmux's own hosted tools (acpmux `hosted_mcp_select::BUILTIN`).
    public static let builtinID = "cmux-hosted"
    /// Most rows one answer lists.
    static let maximumListed = 100

    /// Whether the catalog answered; false lists only cmux's own tools.
    public var available: Bool
    public var servers: [Server]
    public init(available: Bool, servers: [Server]) {
        (self.available, self.servers) = (available, servers)
    }

    /// The connected servers of a `cmux mcp-servers catalog --json` answer (cmux-tui `cli/mcp_servers.rs`):
    /// each entry with a `connectionId` and state `connected`. A refusal or anything malformed lists none.
    public static func fromCatalog(_ data: Data) -> Self {
        let line = data.split(separator: UInt8(ascii: "\n")).last(where: { !$0.isEmpty }).map { Data($0) } ?? Data()
        guard let answer = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              answer["ok"] as? Bool == true else { return Self(available: false, servers: []) }
        let entries = answer["entries"] as? [[String: Any]] ?? []
        let servers = entries.compactMap { entry -> Server? in
            guard let id = entry["connectionId"] as? String, !id.isEmpty, id.utf8.count <= 128,
                  entry["state"] as? String == "connected",
                  let name = entry["name"] as? String, !name.isEmpty else { return nil }
            let title = (entry["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name
            return Server(id: id, name: name, title: title, owner: entry["owner"] as? String, tools: entry["toolCount"] as? Int)
        }
        return Self(available: answer["available"] as? Bool ?? true, servers: Array(servers.prefix(maximumListed)))
    }

    /// The App's answer to `cloudMachine.mcpServers` (the composer's Cloud options, webviews `cloudOptions/McpSection.tsx`):
    /// the signed-in account's connected MCP servers, read with the bundled `cmux mcp-servers catalog --json` (`run`) as
    /// Settings > Integrations > Connections reads them. Signed out, or no CLI, lists only cmux's own hosted tools.
    public static func reader(signedIn: @escaping @MainActor () -> Bool, cli: @escaping @MainActor () async -> URL?,
                              run: @escaping @concurrent @Sendable (URL, [String]) async throws -> (Int32, Data, Data)) -> @MainActor () async -> Self {
        {
            guard signedIn(), let cli = await cli() else { return Self(available: false, servers: []) }
            return await catalog(cli: cli, run: run)
        }
    }

    /// Runs `cmux mcp-servers catalog --json` and reads its answer off the main actor: the answer lists every server
    /// the account connected, so its parse grows with them.
    @concurrent static func catalog(cli: URL, run: @concurrent @Sendable (URL, [String]) async throws -> (Int32, Data, Data)) async -> Self {
        // A refusal prints `{"ok": false, ...}`, which lists none, like a failed run.
        guard let result = try? await run(cli, ["mcp-servers", "catalog", "--json"]) else { return Self(available: false, servers: []) }
        return fromCatalog(result.1)
    }

    /// The page's reply: `{available, builtin, servers}`.
    var reply: [String: Any] {
        ["available": available, "builtin": Self.builtinID, "servers": servers.map(\.reply)]
    }
}
