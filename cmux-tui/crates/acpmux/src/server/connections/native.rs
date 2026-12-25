//! Native CLI sign-in rows and sign-out helpers.

use super::*;

/// Antigravity before Gemini CLI: both keep their Google sign-in under `~/.gemini`, and Antigravity
/// replaced Gemini CLI (Leo, 2026-11-30), so a Mac signed in to Antigravity lists Antigravity only
/// ([`include_native_sign_ins`] drops the Gemini CLI row then).
pub(crate) const NATIVE_SIGN_INS: [(Agent, &str, &str); 4] = [
    (Agent::Antigravity, "antigravity-login", "Antigravity"),
    (Agent::Gemini, "gemini-login", "Gemini CLI"),
    (Agent::Grok, "grok-native-login", "Grok Build"),
    (Agent::Cursor, "cursor-native-login", "Cursor"),
];

/// Muse Code's own sign-in (`cli_identity::muse_sign_in`): no `Agent`, as cmux runs no sign-in
/// for it; it is listed like the others, named for the person when Muse kept their name.
pub(crate) const MUSE_SIGN_IN_ID: &str = "muse-native-login";

/// What `_acpmux/account/sign_out` runs for a native sign-in the accounts list does not hold.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NativeSignOut {
    /// The CLI's own login: its logout, or Gemini CLI's sign-in file (`agent_login::sign_out_in`).
    Agent(Agent),
    /// Muse Code's own login: `muse logout`.
    Muse,
}

/// The native sign-in `id` names, for its sign-out. Antigravity's own login is in the accounts
/// list (`accounts::with_native`), so its sign-out stays there.
pub(crate) fn native_sign_out(id: &str) -> Option<NativeSignOut> {
    if id == MUSE_SIGN_IN_ID {
        return Some(NativeSignOut::Muse);
    }
    NATIVE_SIGN_INS
        .into_iter()
        .find(|(agent, native_id, _)| *native_id == id && *agent != Agent::Antigravity)
        .map(|(agent, _, _)| NativeSignOut::Agent(agent))
}

/// The CLI owns these credentials. They appear in Models without a route or a Cloud credential.
pub(crate) fn native_sign_in(agent: Agent, id: &str, label: &str, cli: &Cli) -> Option<Connection> {
    cli.has_stored_sign_in(agent).then(|| {
        let email = match agent {
            // Grok's file keeps no email: the background `grok whoami` lookup's, once it ran.
            Agent::Grok => cli_identity::grok_email(&cli.store(agent)),
            _ => cli.stored_sign_in_email(agent),
        };
        native_connection(id, agent.name(), label.into(), email)
    })
}

/// A native sign-in's row: signed in, enabled, no route or Cloud credential behind it.
pub(crate) fn native_connection(
    id: &str,
    family: &str,
    label: String,
    email: Option<String>,
) -> Connection {
    Connection {
        id: id.into(),
        credential_instance: None,
        key_revision: None,
        kind: "native-login",
        provider: family.into(),
        families: vec![family.into()],
        label,
        email,
        plan: None,
        signed_in: true,
        sign_in_reason: None,
        enabled: true,
        default_for: vec![],
        serves_cloud: false,
        can_serve_cloud: false,
        can_check_access: false,
        can_replace_key: None,
        endpoint: None,
        expires_at: None,
        endpoint_credentials: None,
        cloud_families: None,
        launch_harness: None,
        particle: false,
    }
}

/// Muse Code's row when it is signed in: titled with the person's name, else "Muse Code".
pub(crate) fn muse_native_sign_in(cli: &Cli) -> Option<Connection> {
    let name = cli_identity::muse_sign_in(&cli_identity::muse_store(cli))?;
    Some(native_connection(
        MUSE_SIGN_IN_ID,
        "muse",
        name.unwrap_or_else(|| "Muse Code".into()),
        None,
    ))
}

/// Every native sign-in on this Mac, in the order Models lists them.
pub(crate) fn native_rows(
    config: &config::Config,
    bindings: Option<&routes::Bindings>,
) -> Vec<Connection> {
    let mut rows = superseded_gemini(
        NATIVE_SIGN_INS
            .into_iter()
            .filter_map(|(agent, id, label)| {
                let cli = crate::server::agent_login::cli_for(config, agent, None)?;
                let mut row = native_sign_in(agent, id, label, &cli)?;
                if let Some(b) = bindings.filter(|_| id == ANTIGRAVITY_LOGIN_ID) {
                    let (en, def) = accounts::antigravity_native_status(b);
                    (row.enabled, row.default_for) =
                        (en, def.then(|| vec!["antigravity".into()]).unwrap_or_default());
                }
                Some(row)
            })
            .collect(),
    );
    rows.extend(muse_native_sign_in(&Cli::default()));
    rows
}

/// The native rows without Gemini CLI's when Antigravity's is there: one Google sign-in, named
/// for the CLI that runs it now.
pub(crate) fn superseded_gemini(mut rows: Vec<Connection>) -> Vec<Connection> {
    if rows.iter().any(|row| row.id == "antigravity-login") {
        rows.retain(|row| row.id != "gemini-login");
    }
    rows
}

/// The CLIs' own sign-ins Models lists (Antigravity, Gemini CLI, Grok Build, Cursor), for the route
/// list's `builtins`, so the model picker names each as Settings does: its family, then its email.
pub(crate) fn native_builtins(config: &config::Config) -> Vec<(String, Option<String>)> {
    native_rows(config, None)
        .into_iter()
        .filter_map(|row| Some((row.families.into_iter().next()?, row.email)))
        .collect()
}

pub(crate) async fn include_native_sign_ins(hub: &Arc<Hub>, mut state: Value) -> Value {
    let Some(connections) = state.get_mut("connections").and_then(Value::as_array_mut) else {
        return state;
    };
    let config = hub.config.read().await.clone();
    if let Ok((rows, claude_available, grok)) = blocking(move || {
        let bindings = routes::bindings(&routes::places(&config).1);
        let claude_available = cfg!(target_os = "macos") && installed_claude_cli(&config).is_some();
        let rows = native_rows(&config, Some(&bindings));
        // A Grok sign-in with no email yet: look it up in the background (`cli_identity`).
        let grok = rows
            .iter()
            .any(|row| row.id == "grok-native-login" && row.email.is_none())
            .then(|| crate::server::agent_login::cli_for(&config, Agent::Grok, None))
            .flatten()
            .map(|cli| (cli.store(Agent::Grok), cli.home(), cli));
        (rows, claude_available, grok)
    })
    .await
    {
        if let Some((store, home, cli)) = grok {
            cli_identity::refresh_grok_later(hub, cli, store, home);
        }
        for row in rows {
            if !connections.iter().any(|c| c["id"].as_str() == Some(row.id.as_str())) {
                connections.push(json!(row));
            }
        }
        state["claude_code_available"] = json!(claude_available);
    }
    state
}

pub(crate) fn installed_claude_cli(config: &config::Config) -> Option<Cli> {
    let mut cli = crate::server::agent_login::cli_for(config, Agent::Claude, None)?;
    let program = Path::new(&cli.program);
    if program.is_absolute() {
        return crate::harness_install::is_executable(program).then_some(cli);
    }
    cli.program = config::which(&cli.program)?;
    Some(cli)
}
