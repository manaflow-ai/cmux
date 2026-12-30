//! What a helper app may ask the daemon for.
//!
//! A helper app is a separate native process cmux shows in a pane. The
//! person grants it an access level in the cmux app; the app tells the
//! daemon (`credential.mint {helper, access}`), which keeps the level in its
//! grant table (`launch_credential/helper_grants.rs`) and hands back a launch
//! credential that names the helper. The helper's `cmux` command line binds
//! each connection it opens with that credential (`helper-bind`,
//! `launch_credential/helper_process.rs`) and sends it with each
//! `cmux.protocol/2` request, so the daemon knows "this request is helper
//! X's" for every line, also a legacy command.
//!
//! Every request a helper sends is checked here before any owner sees it.
//! The level is read from the table at each request, so narrowing or
//! removing it holds from the helper's very next request. A helper whose key
//! has no entry gets nothing.
//!
//! A request with no credential is unchanged: the daemon admits a local
//! connection by its user id. A credential is attribution, not a sandbox: a
//! process of the same user can reach the socket without one. This check
//! makes the honest path (a helper using the `cmux` it was given) do what
//! the person allowed; it does not contain a hostile process.
//!
//! # Classes
//!
//! Each `cmux.protocol/2` operation and each legacy command has one class
//! ([`operations`], [`commands`]):
//!
//! - **see**: allowed at `see` and `control`. Reads of the layout only:
//!   identify, ping and the API description; lists and gets of machines,
//!   sessions, workspaces, screens, panes, tabs, groups, rooms and window
//!   records (with their titles and folders); terminals' and browser tabs'
//!   own rows (title, folder, address; never their content); agents' status;
//!   the session's event stream of those; and the caller's own connection
//!   housekeeping (its client info, cancelling its own request or stream).
//!   Not a terminal's screen, history or scrollback, not chat or transcript
//!   text, not a page's content, not files. The legacy `subscribe` stream
//!   also carries chat events, so it is `control`.
//! - **control**: allowed at `control` only. Everything else the `cmux`
//!   command line can do: terminals (read, write, run), chats, browser
//!   navigation and input, layout changes, processes, git, projects, Cloud
//!   machines and runs.
//! - **never**: refused at every level, because only a person in cmux may:
//!   - what mints, reads, moves or delivers credentials: `credential.*`,
//!     page and agent tokens, the Cloud session and its hand-offs, account,
//!     GitHub and Slack connections (`cloud.owner.*`), machine keys, tunnels
//!     and API keys (`cloud.vm.*`), chat secrets, the vault, renderer grants;
//!   - what answers a consent or approval prompt or widens who may reach
//!     cmux: pairing requests, phone link offers, the page listener, chat
//!     access and sharing, preview links, Computer Use and its approvals,
//!     clipboard and link-open replies, origin confirmations;
//!   - what installs code or changes which build runs: sidebar plugins,
//!     daemon shutdown, live updates;
//!   - settings writes (any setting may govern consent, and this check
//!     cannot tell which do);
//!   - what is the frontend's own (its projection, launch snapshot, browser
//!     provider registration) or already needs the person
//!     (`request_origin::USER_ONLY_OPERATIONS`, imports of another app's
//!     data, binding a connection to another principal).
//!
//!   On top of the lists, [`names_credential`] makes any name with a
//!   credential word as a segment (cookie, password, passkey, secret, token,
//!   credential, keychain, vault) `never`, whatever a list says.
//!
//! The lists are this module's own. The page never-list
//! (`cmux_app_manifest::Capabilities::is_never`) was the starting point for
//! the credential, consent and import rows; the rest of it is not adopted,
//! since it denies a page ordinary things (closing a tab, a terminal's
//! viewer, chats) that a `control` helper may do.
//!
//! A name in no list has no class and is refused (fail closed); so is a line
//! that is neither a catalog operation nor a legacy command (a routed
//! namespace, another wire on the socket).
//!
//! # Refusals
//!
//! The catalog has no error code of its own for these, so a
//! `cmux.protocol/2` refusal is `origin.forbidden` with `details.reason`
//! [`HELPER_ACCESS`] or [`PERSON_ONLY`], and its message starts with that
//! word; a legacy refusal is the error text `helper_access: ...` or
//! `person_only: ...` (as `agents_read_only` does).
//!
//! `agents.appControl` (server/agent_app_control.rs) does not count a helper
//! as an agent: its own grant is the person's more specific answer.
//!
//! One line per helper request goes to the daemon's diagnostics: the helper,
//! the operation, and `allowed` or the refusal's word. Nothing is rate
//! limited.

use cmux_tui_stores::helper_control::{commands, operations};

use serde_json::{Value, json};

use crate::Mux;
use crate::launch_credential::{HELPER_BIND_COMMAND, HelperAccess, HelperGrant};
use crate::resource::ResourceError;
use crate::server::MessageWriter;
use crate::server::agent_app_control::Ask;
use crate::server::remote_relay::MuxRemoteRelayExt;
use crate::workspace_registry::Actor;

/// The refusal word when the helper's level is too low, it has no grant, or
/// the request has no class.
pub(crate) const HELPER_ACCESS: &str = "helper_access";
/// The refusal word for what only a person may do.
pub(crate) const PERSON_ONLY: &str = "person_only";

/// The least a helper needs for a request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum HelperClass {
    Never,
    See,
    Control,
}

/// Name segments that mean a credential: an operation or command with one is
/// [`HelperClass::Never`] whatever its list says.
const CREDENTIAL_WORDS: [&str; 14] = [
    "cookie",
    "cookies",
    "credential",
    "credentials",
    "keychain",
    "passkey",
    "passkeys",
    "password",
    "passwords",
    "secret",
    "secrets",
    "token",
    "tokens",
    "vault",
];

/// Whether `name` has a credential word as a segment (between `.`, `_`, `-`).
pub(crate) fn names_credential(name: &str) -> bool {
    name.split(['.', '_', '-']).any(|segment| CREDENTIAL_WORDS.contains(&segment))
}

fn class_in(name: &str, see: &[&str], never: &[&str], control: &[&str]) -> Option<HelperClass> {
    if names_credential(name) || never.binary_search(&name).is_ok() {
        Some(HelperClass::Never)
    } else if see.binary_search(&name).is_ok() {
        Some(HelperClass::See)
    } else if control.binary_search(&name).is_ok() {
        Some(HelperClass::Control)
    } else {
        None
    }
}

/// The class of a `cmux.protocol/2` operation by its wire name; None when
/// it has none (refused).
pub(crate) fn class_of_operation(name: &str) -> Option<HelperClass> {
    class_in(name, &operations::SEE, &operations::NEVER, &operations::CONTROL)
}

/// The class of a legacy command by its wire name; None when it has none
/// (refused).
pub(crate) fn class_of_command(name: &str) -> Option<HelperClass> {
    class_in(name, &commands::SEE, &commands::NEVER, &commands::CONTROL)
}

/// Why a helper's request is refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Refusal {
    /// Only a person in cmux may.
    PersonOnly,
    /// The helper's level (`has`; None: no grant) is below what the request
    /// needs (`needs`; None: the request has no class, so no level allows it).
    Access { needs: Option<HelperAccess>, has: Option<HelperAccess> },
}

impl Refusal {
    /// The refusal's word: [`HELPER_ACCESS`] or [`PERSON_ONLY`].
    pub(crate) const fn word(self) -> &'static str {
        match self {
            Self::PersonOnly => PERSON_ONLY,
            Self::Access { .. } => HELPER_ACCESS,
        }
    }

    /// `<word>: <name> ...`, the text a person reads.
    pub(crate) fn text(self, name: &str) -> String {
        let level = |access: Option<HelperAccess>| access.map_or("no access", HelperAccess::wire);
        match self {
            Self::PersonOnly => format!("{PERSON_ONLY}: {name}: only a person in cmux can do this"),
            Self::Access { needs: Some(needs), has } => format!(
                "{HELPER_ACCESS}: {name} needs {}; this helper has {}",
                needs.wire(),
                level(has)
            ),
            Self::Access { needs: None, has } => format!(
                "{HELPER_ACCESS}: {name} has no helper access rule, so no helper may ask for it; \
                 this helper has {}",
                level(has)
            ),
        }
    }

    fn resource_error(self, name: &str) -> ResourceError {
        // OriginForbiddenDetails takes no other member: the levels are in
        // the message.
        let details = match self {
            Self::PersonOnly => {
                json!({"derived": "agent", "required": "user", "reason": PERSON_ONLY})
            }
            Self::Access { .. } => json!({"derived": "agent", "reason": HELPER_ACCESS}),
        };
        ResourceError::new(crate::request_origin::ORIGIN_FORBIDDEN, self.text(name), details, false)
    }
}

/// Whether a helper with `grant` (None: no entry) may send a request of
/// `class` (None: no class).
pub(crate) fn decide(
    grant: Option<&HelperGrant>,
    class: Option<HelperClass>,
) -> Result<(), Refusal> {
    let has = grant.map(|grant| grant.access);
    let Some(level) = has else {
        // No grant: nothing is allowed, and nothing is learned about the
        // request's class.
        let needs = match class {
            Some(HelperClass::Control) => Some(HelperAccess::Control),
            Some(HelperClass::See | HelperClass::Never) => Some(HelperAccess::See),
            None => None,
        };
        return Err(Refusal::Access { needs, has });
    };
    match class {
        Some(HelperClass::Never) => Err(Refusal::PersonOnly),
        Some(HelperClass::See) => Ok(()),
        Some(HelperClass::Control) if level == HelperAccess::Control => Ok(()),
        Some(HelperClass::Control) => {
            Err(Refusal::Access { needs: Some(HelperAccess::Control), has })
        }
        None => Err(Refusal::Access { needs: None, has }),
    }
}

/// Checks one request of the helper `key` against its grant as it is now,
/// and writes the request's diagnostics line.
fn check_helper(
    mux: &Mux,
    key: &str,
    name: &str,
    class: Option<HelperClass>,
) -> Result<(), Refusal> {
    let decision = decide(mux.helper_grant(key).as_ref(), class);
    match decision {
        Ok(()) => mux.report_internal_note(format!("helper {key}: {name}: allowed")),
        Err(refusal) => {
            mux.report_internal_diagnostic(format!("helper {key}: {name}: {}", refusal.word()));
        }
    }
    decision
}

/// The check of a `cmux.protocol/2` catalog operation whose actor is
/// resolved (`origin_gate::handle_resource_line`): any actor but a helper
/// passes.
pub(super) fn check_operation(
    mux: &Mux,
    actor: &Actor,
    operation: crate::resource::ResourceOperation,
) -> Result<(), ResourceError> {
    let Actor::Helper { id } = actor else { return Ok(()) };
    let name = operation.wire_name();
    check_helper(mux, id, name, class_of_operation(name))
        .map_err(|refusal| refusal.resource_error(name))
}

/// The helper a line is from: the one its connection is bound to
/// (`helper-bind`), else the one its `credential` member names. A credential
/// that does not verify, or that names no helper, is the dispatcher's to
/// judge.
fn helper_of(mux: &Mux, client: u64, line: &Value) -> Option<String> {
    if let Some(key) = mux.helper_connection(client) {
        return Some(key);
    }
    let credential = line.get("credential").and_then(Value::as_str)?;
    if !crate::launch_credential::names_helper(credential) {
        return None;
    }
    let connection = super::connection_actor(mux, client);
    match mux.request_actor(connection, Some(credential)) {
        Ok(Actor::Helper { id }) => Some(id),
        _ => None,
    }
}

/// `helper-bind {credential}`: the first line of a helper app's `cmux` on a
/// connection. A refused bind closes the connection: nothing a helper sends
/// runs on a connection the daemon takes for the local user's.
fn bind(mux: &Mux, client: u64, line: &Value, writer: &MessageWriter) -> bool {
    let id = line.get("id").cloned();
    let local = mux.control_clients().is_unix(client) && !mux.is_remote_client(client);
    let bound = match line.get("credential").and_then(Value::as_str) {
        Some(credential) if local => mux.bind_helper_connection(client, credential),
        Some(_) => Err("credential_not_local"),
        None => Err("credential_missing"),
    };
    match bound {
        Ok(key) => {
            mux.report_internal_note(format!("helper {key}: bound connection {client}"));
            crate::server::responses::send_response(
                writer,
                crate::server::Response {
                    id,
                    ok: true,
                    data: Some(json!({"helper": key})),
                    error: None,
                    error_code: None,
                    error_delivery: None,
                },
            )
        }
        Err(reason) => {
            mux.report_internal_diagnostic(format!(
                "helper bind refused on connection {client}: {reason}"
            ));
            let text = format!("{HELPER_ACCESS}: {}: {reason}", HELPER_BIND_COMMAND);
            crate::server::responses::send_request_error(writer, id, &text);
            false
        }
    }
}

/// Refuses a helper's line that its grant does not allow, before any owner
/// sees it, and answers `helper-bind`. Covers legacy commands, routed
/// namespaces and every other wire; a catalog operation is checked where its
/// actor is resolved ([`check_operation`]). None lets the line through (one
/// atomic load and one substring search for a line of a connection that is no
/// helper's and carries no credential).
pub(in crate::server) fn refuse_line(
    mux: &Mux,
    client: u64,
    message: &str,
    writer: &MessageWriter,
) -> Option<bool> {
    let bound = mux.helper_connection(client);
    if bound.is_none() && !message.contains("\"credential\"") {
        return None;
    }
    let Ok(line) = serde_json::from_str::<Value>(message) else {
        // Not JSON: no owner runs it. A helper's connection hears why.
        bound.as_ref()?;
        let text = format!("{HELPER_ACCESS}: this request is not a cmux request");
        return Some(crate::server::responses::send_request_error(writer, None, &text));
    };
    if line.get("cmd").and_then(Value::as_str) == Some(HELPER_BIND_COMMAND) {
        return Some(bind(mux, client, &line, writer));
    }
    let ask = Ask::of(&line);
    if matches!(ask, Ask::Resource(Some(_))) {
        return None;
    }
    let key = helper_of(mux, client, &line)?;
    let (name, class) = match &ask {
        Ask::Legacy(name) => ((*name).to_string(), class_of_command(name)),
        Ask::Resource(_) => {
            let name = line.get("operation").and_then(Value::as_str).unwrap_or("this operation");
            // A routed namespace has no class; a credential word in its name
            // still says why.
            (name.to_string(), names_credential(name).then_some(HelperClass::Never))
        }
        Ask::Other => ("this request".to_string(), None),
    };
    let refusal = check_helper(mux, &key, &name, class).err()?;
    if let Ask::Resource(_) = ask {
        let response = crate::resource_router::malformed_resource_response(
            message,
            refusal.resource_error(&name),
        );
        return Some(writer.send_control(&response).is_ok());
    }
    let id = line.get("id").cloned();
    Some(crate::server::responses::send_request_error(writer, id, &refusal.text(&name)))
}

#[cfg(test)]
#[path = "helper_control_tests.rs"]
mod tests;
