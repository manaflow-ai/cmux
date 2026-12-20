//! Scope the MCP servers and app endpoints available to a chat.

use super::*;

/// Old bundled CLIs replace a missing state/app.sock with their
/// own build's app even when the two builds differ. They do honor an
/// explicit global --app-socket and a non-default browser host pin.
/// Current CLIs additionally follow the daemon link on every call.
pub(crate) fn pin_chief_mcp(args: &mut Vec<String>, env: &mut Vec<(String, String)>) {
    if !args.first().is_some_and(|arg| arg == "mcp") {
        return;
    }
    let get = |name: &str| {
        env.iter()
            .rev()
            .find(|(key, _)| key == name)
            .map(|(_, v)| v.clone())
            .filter(|v| !v.is_empty())
    };
    if get("CMUX_CHIEF_OWNER_SOCKET").is_none() {
        return;
    }
    if let Some(control) = get("CMUX_SOCKET_PATH") {
        args.splice(0..0, ["--app-socket".to_owned(), control.clone()]);
        // Distinguish this compatibility pin from an explicit app the
        // person named when the CLI resolves an existing owner chat.
        env.retain(|(key, _)| key != "CMUX_CHIEF_MCP_APP_PIN");
        env.push(("CMUX_CHIEF_MCP_APP_PIN".into(), control));
    }
    if let Some((_, socket)) = chief_browser_route(env) {
        env.retain(|(key, _)| key != "CMUX_BROWSER_HOST_SOCKET");
        env.push(("CMUX_BROWSER_HOST_SOCKET".into(), socket.display().to_string()));
    }
}

/// Re-evaluate the owning daemon link at each gateway launch. The old
/// CLI reads only this resolved browser socket from its environment.
pub(crate) fn chief_browser_route(env: &[(String, String)]) -> Option<(PathBuf, PathBuf)> {
    use cmux_tui_platform::browser_host_socket as host;
    let get = |name: &str| {
        env.iter().rev().find(|(k, _)| k == name).map(|(_, v)| v).filter(|v| !v.is_empty())
    };
    get("CMUX_CHIEF_OWNER_SOCKET")?;
    let daemon = PathBuf::from(get("CMUX_TUI_SOCKET")?);
    let socket = host::for_daemon(&host::daemon_target(&daemon));
    Some((daemon, socket))
}

/// Use the same bounded, per-binary probe for a kept gateway
/// as for a fresh registration.
#[cfg(unix)]
pub(crate) fn gateway_cli(path: &Path) -> bool {
    path.is_absolute() && cmux_mcp::serves_mcp(path)
}

/// A verified app launch may use an external acpmux without a
/// sibling CLI. Only the original app may supply this fallback.
#[cfg(unix)]
pub(crate) fn chief_cli(configured: Option<PathBuf>, original: Option<&str>) -> Option<PathBuf> {
    configured
        .filter(|p| p.is_absolute())
        .or_else(|| original.map(PathBuf::from).filter(|p| p.is_absolute() && is_executable(p)))
}

impl AgentTools {
    /// The tools for one session: the servers its env keeps
    /// ([`SERVERS_ENV`]) and the cmux tool list it may use ([`MCP_TOOLS_ENV`]).
    ///
    /// In per-workspace display mode the session gets no Computer Use
    /// server (fail closed: the worker drives the machine's desktop, never
    /// the session's own display).
    pub fn scoped(mut self, session_env: &BTreeMap<String, String>) -> Self {
        // No `cmux` server once the person turned it off ([`agents_get_cmux`]),
        // except for a Chief turn (a preset that names its own cmux tools,
        // `MCP_TOOLS_ENV`; `config/chief_builtins.rs`). The Chief is cmux's own
        // orchestrator, not one of the person's agents: its turns work only
        // through those tools (agents_snapshot, agents_terminal_send, …), and its
        // preset already limits them to that list, so it keeps the server
        // whatever the answer (decided 2026-11-14).
        // A chat started from another Mac follows that Mac's answer (`TOOLS_ANSWER_ENV`).
        let yes = match session_env.get(TOOLS_ANSWER_ENV).map(String::as_str) {
            Some("on") => true,
            Some(_) => false,
            None => self.cmux_for_agents,
        };
        if !yes && !session_env.contains_key(MCP_TOOLS_ENV) {
            self.servers.retain(|s| s.name != CMUX_SERVER);
        }
        // A chat whose memory followed it here keeps it, reaching the owner it used
        // (`memory_follow.rs`), before the server filter below narrows the list.
        if let Some(followed) = crate::memory_follow::followed(session_env)
            && let Some(chief) = self.memory_follow.clone()
        {
            if !self.servers.iter().any(|s| s.name == MEMORY_SERVER_NAME) {
                self.servers.push(McpServer {
                    name: MEMORY_SERVER_NAME.into(),
                    command: chief,
                    args: vec!["agent-memory".into(), "mcp".into()],
                    env: vec![],
                });
            }
            let env = crate::memory_follow::server_env(&followed);
            for server in self.servers.iter_mut().filter(|s| s.name == MEMORY_SERVER_NAME) {
                let followed_key = |k: &str| {
                    k == crate::memory_follow::OWNER_ENV
                        || k == crate::memory_follow::OWNER_ARGS_ENV
                };
                server.env.retain(|(k, _)| !followed_key(k));
                server.env.extend(env.iter().cloned());
            }
        }
        let keep = session_env.get(SERVERS_ENV).map(|v| v.trim()).filter(|v| !v.is_empty());
        if let Some(keep) = keep {
            let keep: Vec<&str> = keep.split(',').map(str::trim).collect();
            self.servers.retain(|s| keep.contains(&s.name.as_str()));
        }
        // The chat's chosen hosted MCP servers (`hosted_mcp_select.rs`, the composer's Cloud
        // options): none chosen takes `cmux-hosted` out; else its server filters by the list.
        let hosted_env = crate::hosted_mcp_select::SESSION_SERVERS_ENV;
        if let Some(chosen) = session_env.get(hosted_env) {
            let selection = crate::hosted_mcp_select::Selection::parse(Some(chosen.as_str()));
            if selection.is_some_and(|s| !s.keeps_any()) {
                self.servers.retain(|s| s.name != crate::hosted_mcp::SERVER_NAME);
            }
            for server in
                self.servers.iter_mut().filter(|s| s.name == crate::hosted_mcp::SERVER_NAME)
            {
                server.env.retain(|(k, _)| k != hosted_env);
                server.env.push((hosted_env.to_owned(), chosen.clone()));
            }
        }
        let tools = session_env.get(MCP_TOOLS_ENV);
        let engine = session_env.get(CHIEF_ENGINE_ENV);
        let gh = if self.servers.iter().any(|s| s.name == crate::acpmux_mcp_names::SERVER_NAME) {
            gh_env(session_env, || crate::login_env::every_child_pairs(Some(session_env)))
        } else {
            Vec::new()
        };
        // An unfurled tools-mcp launch combines its servers' env. Keep
        // their common probed CLI when present (one launch cannot use
        // two different CMUX_BINs). A chat may exclude both servers.
        let cli = self
            .servers
            .iter()
            .filter(|s| {
                matches!(
                    s.name.as_str(),
                    crate::hosted_mcp::SERVER_NAME | crate::cloud_repo_mcp::SERVER_NAME
                )
            })
            .flat_map(|s| &s.env)
            .find(|(k, _)| k == crate::hosted_mcp::CMUX_BIN_ENV)
            .map(|(_, v)| v.clone())
            .or_else(|| session_env.get(crate::hosted_mcp::CMUX_BIN_ENV).cloned());
        for server in &mut self.servers {
            server.env.retain(|(k, _)| k != MCP_TOOLS_ENV && k != CHIEF_ENGINE_ENV);
            if server.name == "cmux"
                && let Some(engine) = engine
            {
                server.env.push((CHIEF_ENGINE_ENV.to_owned(), engine.clone()));
            }
            if session_env.contains_key(crate::config::chief_builtins::APP_ROUTE) {
                // The nested servers override their parent's environment.
                // Scope only the specific socket each one consumes. Keep
                // the commands whose capabilities resolve already probed.
                let keys: &[&str] = match server.name.as_str() {
                    CMUX_SERVER => {
                        // Even without a folded acpmux server the chat
                        // CLI needs its agent daemon while the app is down.
                        server.env.retain(|(k, _)| {
                            !matches!(k.as_str(), "ACPMUX_SOCKET" | "ACPMUX_HOME")
                        });
                        server.env.push((
                            "ACPMUX_SOCKET".into(),
                            crate::config::socket_path().display().to_string(),
                        ));
                        server.env.push(("ACPMUX_HOME".into(), home_env()));
                        crate::config::chief_builtins::ROUTE_KEYS
                    }
                    // These can run without a local cmux server. In
                    // particular a Cloud launcher's hosted server starts
                    // with no CLI. The app-bound chat must still use its
                    // own app for minting, never the launcher's relay.
                    crate::hosted_mcp::SERVER_NAME
                    | crate::acpmux_mcp_names::SERVER_NAME
                    | crate::subsession_mcp::SERVER_NAME => {
                        if let Some(value) = &cli {
                            server.env.retain(|(k, _)| k != crate::hosted_mcp::CMUX_BIN_ENV);
                            server
                                .env
                                .push((crate::hosted_mcp::CMUX_BIN_ENV.into(), value.clone()));
                        }
                        APP_CONTROL_KEYS
                    }
                    crate::computer_use::mcp::SERVER_NAME => {
                        &[crate::computer_use::client::DAEMON_SOCKET_ENV]
                    }
                    crate::cloud_repo_mcp::SERVER_NAME => &["CMUX_SOCKET_PATH"],
                    _ => &[],
                };
                server.env.retain(|(key, _)| !keys.contains(&key.as_str()));
                server.env.extend(
                    keys.iter().filter_map(|&key| {
                        session_env.get(key).map(|v| (key.to_owned(), v.clone()))
                    }),
                );
                if server.name == CMUX_SERVER {
                    crate::config::chief_builtins::bind_workspace(&mut server.env, session_env);
                    pin_chief_mcp(&mut server.args, &mut server.env);
                }
            }
            // The `acpmux` server's `pr_state` runs the agent's own `gh`: it gets the agent's gh
            // sign-in, which a client that passes a stdio server only an allowlisted env (Codex)
            // leaves out.
            if server.name == crate::acpmux_mcp_names::SERVER_NAME {
                server.env.retain(|(k, _)| !GH_ENV.contains(&k.as_str()));
                server.env.extend(gh.iter().cloned());
            }
            // The `acpmux` server gets the list too: folded, `cmux` filters its
            // tools by the same names; standalone (cmux off or missing, so no
            // fold) the server's own filter is the only one (`acpmux_mcp::allowed`).
            if (server.name == "cmux" || server.name == crate::acpmux_mcp_names::SERVER_NAME)
                && let Some(tools) = tools
            {
                server.env.push((MCP_TOOLS_ENV.to_owned(), tools.clone()));
            }
        }
        if self.displays.is_some() {
            self.servers.retain(|s| s.name != crate::computer_use::mcp::SERVER_NAME);
        }
        self
    }
}
