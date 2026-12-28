//! Part of `Hub`; see `hub/mod.rs`. A chat moved to another of the person's machines runs there on
//! that machine's own sign-in, never on one carried from the machine it left.
//!
//! Leo, 2026-12-13: "the session/process should be able to run anywhere, but the view of it should
//! be able to still stay on one mac", and "i dont want it to look like it's some weird sub sharing
//! thing ... it's just purely about using different computers for the exact same session". RFD
//! 0074 (one session, many views) and RFD 0267 (the machine starts the chat on its own login).
//!
//! 1. [`Hub::own_login_here`]: `transfer_preflight` and `transfer_receive` refuse a chat whose
//!    harness this machine is positively not signed in to, before the source freezes or copies
//!    anything: "Claude Code is not signed in on <machine>: sign in on <machine> first". The chat
//!    stays where it runs; nothing is half-moved.
//! 2. [`refuse_carried_login`]: `transfer_finish` refuses a provider login (OAuth token, API key)
//!    carried with the finish on any machine but a cmux Cloud VM, whose owner path RFD 0267
//!    retires on its own: no login goes from one of the person's computers to another.
//!
//! Only positive evidence of no sign-in refuses: a check that cannot tell (a login kept where
//! acpmux does not read, a custom model route, agent launches off) lets the move run, as before.
//! Not a sign-in prompt: the person signs in on that machine with its own login command.

use super::*;
use crate::harness_health::Auth;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// Env that sends Claude Code to a route of its own (a gateway, a cloud provider), whose sign-in
/// is not the subscription login read here: such a harness is never refused by this check.
const CLAUDE_ROUTE_ENV: &[&str] = &[
    "ANTHROPIC_BASE_URL",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
];

/// What this machine shows of the harness's own sign-in, read from files and its own checks only
/// (never a keychain secret, never a value).
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Seen {
    /// `harness_health::fresh_auth`: Ok(state, detail), or Err when nothing here could tell.
    pub fresh: Result<(Auth, String), String>,
    /// The harness runs Claude Code itself (its program is named for it), on no route of its own.
    pub claude_cli: bool,
    /// Claude Code's config names a signed-in account (`oauthAccount` in `.claude.json`): on a
    /// Mac its token is in the keychain, which acpmux never reads; this file says it is there.
    pub claude_account: bool,
    /// The last health check, or a chat's own handshake here, found it signed in.
    pub health_signed_in: bool,
}

/// Why `seen` is no sign-in this chat could start on, or None: the move may run.
pub(super) fn signed_out_why(seen: &Seen) -> Option<String> {
    match &seen.fresh {
        Ok((Auth::SignedOut | Auth::Expired, detail)) => Some(detail.clone()),
        Ok(_) => None,
        Err(_) if seen.claude_cli && !seen.claude_account && !seen.health_signed_in => {
            Some("no Claude Code login on this machine".to_owned())
        }
        Err(_) => None,
    }
}

/// The words of a refusal: what is not signed in, where, and what to run there.
pub(super) fn signed_out_error(
    harness: &str,
    family: &str,
    machine: &str,
    login: Option<&str>,
    detail: &str,
) -> RpcError {
    let agent = match family {
        f if f.starts_with("claude") => "Claude Code".to_owned(),
        "codex" => "Codex".to_owned(),
        "antigravity" => "Antigravity".to_owned(),
        _ => harness.to_owned(),
    };
    let how = login.map(|l| format!(" (`{l}` there)")).unwrap_or_default();
    let message = format!(
        "transfer.signed_out: {agent} is not signed in on {machine}: sign in on {machine} \
         first{how}, then move the chat. It runs there on that machine's own login; no login \
         is copied from here. ({detail})"
    );
    RpcError::new(-32000, message).with_data(json!({
        "reason": "transfer.signed_out",
        "harness": harness,
        "machine": machine,
        "login": login,
        "retryable": true,
    }))
}

/// A finish that carries a provider login is refused on any machine but a cmux Cloud VM
/// (`cloud_vm`): a moved chat starts on the login the machine already has. Names only in the
/// words; never a value.
pub(super) fn refuse_carried_login(
    credential: Option<&crate::agent_credentials::AgentCredential>,
    cloud_vm: bool,
) -> Result<(), RpcError> {
    let Some(credential) = credential.filter(|_| !cloud_vm) else { return Ok(()) };
    let names: Vec<&str> = credential.names().collect();
    Err(RpcError::new(
        -32000,
        format!(
            "transfer.carried_login: this machine runs a moved chat on its own sign-in and \
             takes no login from another machine ({}): sign in here instead",
            names.join(", ")
        ),
    )
    .with_data(json!({"reason": "transfer.carried_login", "names": names})))
}

/// Whether Claude Code's config in `env` (`CLAUDE_CONFIG_DIR`, else `HOME`) names a signed-in
/// account. Reads only `oauthAccount`'s presence.
pub(super) fn claude_account_named(env: &BTreeMap<String, String>) -> bool {
    let file = match env.get("CLAUDE_CONFIG_DIR").filter(|d| !d.is_empty()) {
        Some(dir) => PathBuf::from(dir).join(".claude.json"),
        None => match env
            .get("HOME")
            .filter(|h| !h.is_empty())
            .map(PathBuf::from)
            .or_else(dirs::home_dir)
        {
            Some(home) => home.join(".claude.json"),
            None => return false,
        },
    };
    account_in(&file)
}

fn account_in(file: &Path) -> bool {
    std::fs::read(file)
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| v.get("oauthAccount").map(|a| a.is_object()))
        .unwrap_or(false)
}

/// [`Seen`] for harness `id` here: blocking (a profile's own check may run a command).
fn look(
    id: &str,
    profile: &crate::config::HarnessProfile,
    notes: Option<&crate::config::profiles::AuthNotes>,
    health_signed_in: bool,
) -> (Seen, String, Option<String>) {
    let fresh = crate::harness_health::fresh_auth(id, profile, notes);
    let subject = crate::harness_health::Subject::of(id, profile, notes);
    let (family, login, claude_cli, env) = match &subject {
        Some(s) => {
            let program = Path::new(&s.program)
                .file_name()
                .map(|n| n.to_string_lossy().to_lowercase())
                .unwrap_or_default();
            let env = crate::login_env::effective_for(Some("claude"), &s.env);
            let routed =
                CLAUDE_ROUTE_ENV.iter().any(|k| env.get(*k).is_some_and(|v| !v.is_empty()))
                    || !s.unresolved.is_empty();
            let claude = s.family.starts_with("claude") && program.contains("claude") && !routed;
            let login = s
                .login
                .clone()
                .or_else(|| crate::harness_health::builtin_login(&s.family).map(str::to_owned));
            (s.family.clone(), login, claude, env)
        }
        None => (String::new(), None, false, BTreeMap::new()),
    };
    let claude_account = claude_cli && claude_account_named(&env);
    (Seen { fresh, claude_cli, claude_account, health_signed_in }, family, login)
}

/// A configured, enabled, signed-in account route on this machine that can serve a moved chat's
/// harness family even when the harness's built-in CLI login is signed out or unused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::hub) struct TargetAccountRoute {
    pub id: String,
    pub name: String,
    pub is_default: bool,
}

fn normalize_family(family: &str) -> &str {
    if family.starts_with("claude") { "claude" } else { family }
}

fn is_builtin_route_id(id: &str) -> bool {
    id == crate::routes::CODEX_LOGIN_ROUTE_ID || id == "claude-login" || id == "antigravity-login"
}

fn antigravity_signed_in_at(store: &Path) -> bool {
    let token_files = [
        store.join("antigravity-acp/acp_token.json"),
        store.join("antigravity-cli/antigravity-oauth-token"),
    ];
    token_files
        .iter()
        .any(|path| std::fs::metadata(path).is_ok_and(|meta| meta.is_file() && meta.len() > 0))
        || crate::agent_login::antigravity_keychain::present(store)
}

fn route_is_ready(route: &crate::routes::Route, family: &str, state: &Path, now_secs: u64) -> bool {
    use crate::routes::RouteKind;
    if route.file.disabled || is_builtin_route_id(&route.id) || !route.serves(family) {
        return false;
    }
    match route.file.kind {
        RouteKind::DirectSubscription => {
            let Some(home) = route.file.account_home.as_deref() else { return false };
            let path = Path::new(home);
            match family {
                "claude" => crate::agent_login::account::claude_login(Some(path)).signed_in,
                "codex" => crate::agent_login::account::codex_login(path).signed_in,
                "antigravity" => antigravity_signed_in_at(path),
                _ => false,
            }
        }
        RouteKind::ChatgptPlan => {
            crate::chatgpt::store::metadata(state, &route.id).is_some_and(|meta| meta.signed_in())
        }
        RouteKind::ClaudeToken => {
            route.file.secret.is_some()
                && route.file.claude_token_expires_at.is_none_or(|exp| now_secs < exp)
        }
        RouteKind::DirectApiKey => route.file.secret.is_some(),
        RouteKind::GrokPlan | RouteKind::CopilotPlan | RouteKind::KimiPlan => {
            crate::subscriptions::Provider::for_kind(route.file.kind)
                .is_some_and(|provider| provider.signed_in(state, &route.id))
        }
        // fleet-only-ok: exhaustive match on existing RouteKind enum variants in acpmux
        RouteKind::Subrouter
        | RouteKind::Cliproxyapi
        | RouteKind::CustomAnthropic
        | RouteKind::CustomOpenai => true,
    }
}

/// Finds an enabled, signed-in non-builtin route on this machine that can run `family` (e.g., an
/// isolated `~/.cmux/accounts/*` subscription login, API key, or managed plan route). Checks the
/// family/global default binding first, then falls back to any other ready route serving `family`.
/// Reads only local route files and login presence metadata (never copies or resolves secrets).
pub(in crate::hub) fn signed_in_route_for_family(
    dir: Option<&Path>,
    state: &Path,
    family: &str,
    now_secs: u64,
) -> Option<TargetAccountRoute> {
    let family = normalize_family(family);
    if family.is_empty() {
        return None;
    }
    let (routes, _) = crate::routes::load(dir);
    if routes.is_empty() {
        return None;
    }
    let bindings = crate::routes::bindings(state);
    if let Some((bound_id, _)) = crate::routes::bound_route(&bindings, "", None, family)
        && let Some(route) = routes.iter().find(|r| r.id == bound_id)
        && route_is_ready(route, family, state, now_secs)
    {
        return Some(TargetAccountRoute {
            id: route.id.clone(),
            name: route.name(),
            is_default: true,
        });
    }
    routes.iter().find(|route| route_is_ready(route, family, state, now_secs)).map(|route| {
        TargetAccountRoute { id: route.id.clone(), name: route.name(), is_default: false }
    })
}

/// Whether `own_login_here` should skip its local sign-in check on a Cloud VM.
///
/// Managed/team Cloud VMs (and tests modeling one) run chats on the team model plane.
/// Personal Cloud V3 owner VMs (`vm-kind == "owner"`, no `/srv/team`) run on the VM's own
/// sign-in whenever no Cloud model plane backs the harness: Antigravity never uses the Cloud
/// model plane, and Claude/Codex only skip local login checks when a model plane is configured.
pub(super) fn skip_own_login_on_cloud(
    cloud_vm_for_test: bool,
    is_cloud_vm: bool,
    owner_vm: bool,
    family: &str,
    has_model_plane: bool,
) -> bool {
    if cloud_vm_for_test {
        return true;
    }
    if !is_cloud_vm {
        return false;
    }
    if !owner_vm {
        return true;
    }
    normalize_family(family) != "antigravity" && has_model_plane
}

impl Hub {
    /// This machine is a cmux Cloud VM, the one place a moved chat may take its owner's login.
    pub(super) fn cloud_target(&self) -> bool {
        #[cfg(test)]
        if self.cloud_vm_for_test.load(std::sync::atomic::Ordering::Relaxed) {
            return true;
        }
        crate::cloud_host::is_cloud_vm()
    }

    /// Refuses a chat landing on `harness` here when this machine is positively not signed in to
    /// it ([`signed_out_why`]) and has no signed-in configured route for its family
    /// ([`signed_in_route_for_family`]). Managed/team Cloud VMs and owner Cloud VMs backed by a
    /// Cloud model plane are never asked; with agent launches off nothing is read and nothing
    /// refused.
    pub(super) async fn own_login_here(&self, harness: &str) -> Result<(), RpcError> {
        if crate::launch_policy::agent_launch_disabled() {
            return Ok(());
        }
        let (profile, notes, dir, state, cfg_family) = {
            let cfg = self.config.read().await;
            let notes = cfg.profile_meta.get(harness).and_then(|m| m.auth.clone());
            let (dir, state) = crate::routes::places(&cfg);
            let cfg_family = cfg.family(harness);
            (cfg.harnesses.get(harness).cloned(), notes, dir, state, cfg_family)
        };
        // A harness not configured here is `received_harness`'s refusal, not this one.
        let Some(profile) = profile else { return Ok(()) };
        let family_hint =
            cfg_family.unwrap_or_else(|| crate::config::name_agent(harness).to_owned());
        #[cfg(test)]
        let cloud_test = self.cloud_vm_for_test.load(std::sync::atomic::Ordering::Relaxed);
        #[cfg(not(test))]
        let cloud_test = false;
        let is_cloud = crate::cloud_host::is_cloud_vm();
        let owner_vm = is_cloud && crate::hub::vm_host::cmux_vm_at(&self.vm_marker_root());
        let has_model_plane = owner_vm && !crate::cloud_model_plane::image_plane().is_empty();
        if skip_own_login_on_cloud(cloud_test, is_cloud, owner_vm, &family_hint, has_model_plane) {
            return Ok(());
        }
        let health_signed_in =
            self.health.rows().iter().any(|r| r.id == harness && r.auth == Auth::SignedIn);
        let id = harness.to_owned();
        let now_secs = crate::store::now_ms() / 1000;
        let looked = tokio::task::spawn_blocking(move || {
            let (seen, family, login) = look(&id, &profile, notes.as_ref(), health_signed_in);
            let eff_family = if !family.is_empty() { family } else { family_hint };
            let route = signed_in_route_for_family(dir.as_deref(), &state, &eff_family, now_secs);
            (seen, eff_family, login, route)
        })
        .await;
        let Ok((seen, family, login, route)) = looked else { return Ok(()) };
        if route.is_some() {
            return Ok(());
        }
        match signed_out_why(&seen) {
            None => Ok(()),
            Some(detail) => Err(signed_out_error(
                harness,
                &family,
                &crate::pairing::machine_name(),
                login.as_deref(),
                &detail,
            )),
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_own_login_tests.rs"]
mod tests;
