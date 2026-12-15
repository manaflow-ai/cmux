//! `cmux mcp` messages in English and Japanese, like the rest of the CLI
//! (crate::localization picks the language from the locale).

pub(super) struct Messages {
    pub usage: &'static str,
    /// Off because the person turned cmux's tools off for their coding
    /// agents (`agents.cmuxMcp` `off`, no `mcp.enabled`). `{path}`: the
    /// settings file.
    pub disabled: &'static str,
    /// Off because the settings file says `"mcp": {"enabled": false}`, which
    /// wins over `agents.cmuxMcp`. `{path}`: the settings file.
    pub switched_off: &'static str,
    pub config_invalid: &'static str,
}

static ENGLISH: Messages = Messages {
    usage: "usage: cmux mcp serve [--all-tools] | cmux mcp tools [--json] | cmux mcp status|install|uninstall|verify\n\n  serve  Serve cmux tools to an MCP client on stdin and stdout. Agents you start in\n         cmux (Claude Code and Codex in its terminals and agent chats) get them unless you\n         turn off Settings > Agents > cmux Tools for Agents in cmux (cmux settings\n         set agents.cmuxMcp off --confirm); the Chief always has them. It offers\n         two tools, cmux_docs and cmux_exec, that search every cmux tool and run scripts\n         that call them; --all-tools offers every tool directly\n  tools  List the tools serve offers and the operations it leaves out\n  status, install, uninstall, verify  Put cmux's server in the agents you run in other terminals (Claude Code, Codex, OpenCode, Gemini CLI, Cursor, Qwen Code): `cmux mcp install --help`",
    disabled: "cmux's tools are off for agents (agents.cmuxMcp is \"off\" in {path}). To turn them on, choose On in cmux Settings > Agents > cmux Tools for Agents in cmux, or run `cmux settings set agents.cmuxMcp on --confirm` and approve it in cmux. Then restart this agent or reconnect its cmux MCP server (/mcp in Claude Code).",
    switched_off: "cmux's MCP server is off: {path} sets \"mcp\": {\"enabled\": false}, which keeps cmux's tools from every agent. Remove that setting from the file (or set it to true), then restart this agent or reconnect its cmux MCP server (/mcp in Claude Code).",
    config_invalid: "the MCP server stays off because the settings file cannot be read: {error}",
};

static JAPANESE: Messages = Messages {
    usage: "使い方: cmux mcp serve [--all-tools] | cmux mcp tools [--json] | cmux mcp status|install|uninstall|verify\n\n  serve  標準入出力で MCP クライアントに cmux のツールを提供します。cmux で起動したエージェント\n         (cmux のターミナルとエージェントチャットの Claude Code と Codex) には標準で提供されます\n         (設定 > エージェント > 「cmux 内のエージェント用 cmux ツール」でオフにできます:\n         cmux settings set agents.cmuxMcp off --confirm)。Chief は常に使えます。\n         提供するのは cmux_docs と cmux_exec の 2 つで、すべての cmux ツールを検索し、それらを呼ぶスクリプトを実行します。\n         --all-tools を付けるとすべてのツールを直接提供します\n  tools  serve が提供するツールと、除外する操作を一覧表示\n  status, install, uninstall, verify  ほかのターミナルで使うエージェント (Claude Code、Codex、OpenCode、Gemini CLI、Cursor、Qwen Code) に cmux のサーバーを追加します: `cmux mcp install --help`",
    disabled: "エージェントでの cmux のツールはオフです ({path} の agents.cmuxMcp が \"off\" です)。オンにするには、cmux の設定 > エージェント > 「cmux 内のエージェント用 cmux ツール」で「オン」を選ぶか、`cmux settings set agents.cmuxMcp on --confirm` を実行して cmux で承認してください。そのあと、このエージェントを再起動するか、cmux の MCP サーバーに再接続してください (Claude Code では /mcp)。",
    switched_off: "cmux の MCP サーバーはオフです: {path} に \"mcp\": {\"enabled\": false} があり、すべてのエージェントで cmux のツールが使えません。ファイルからこの設定を削除して (または true にして) から、このエージェントを再起動するか、cmux の MCP サーバーに再接続してください (Claude Code では /mcp)。",
    config_invalid: "設定ファイルを読み取れないため、MCP サーバーはオフのままです: {error}",
};

/// The messages for the CLI's language.
pub(super) fn messages() -> &'static Messages {
    let japanese = crate::localization::catalog_for_locale("ja");
    if std::ptr::eq(crate::localization::catalog(), japanese) { &JAPANESE } else { &ENGLISH }
}

/// Every locale's messages (tests).
#[cfg(test)]
pub(super) fn all() -> [&'static Messages; 2] {
    [&ENGLISH, &JAPANESE]
}
