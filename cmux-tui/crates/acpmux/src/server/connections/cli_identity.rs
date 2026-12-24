//! Who a CLI's own sign-in is for, when its files do not say: Settings > Models names each native
//! sign-in by its account, never only by the CLI.
//!
//! - Grok: `auth.json` keeps the session (`cursor::session`) with `email: null`; `grok whoami
//!   --format json` asks xAI (`userInfo.email`). That is a network round trip, so it never runs on
//!   the request that builds the Models state: [`grok_email`] answers from a cache keyed by the
//!   sign-in file's size and time, and [`refresh_grok_later`] fills it once per sign-in, in the
//!   background, bounded by [`WHOAMI_TIMEOUT`], then announces the new state.
//! - Muse Code: `$XDG_CONFIG_HOME/muse/auth.json` (else `~/.config/muse`) with a `providers.meta`
//!   entry; it keeps the person's name (`user_full_name`), no email.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use serde_json::Value;
use tokio::io::AsyncReadExt;
use zeroize::Zeroizing;

use crate::agent_login::Cli;
use crate::hub::Hub;

/// The longest `grok whoami` may take before the row stays without an email.
// timeout: best-effort background label lookup (`grok whoami`); past 10s the child is killed and Settings simply omits the email.
pub(super) const WHOAMI_TIMEOUT: Duration = Duration::from_secs(10);
/// The most of `grok whoami`'s output read: its JSON is a few hundred bytes.
const WHOAMI_LIMIT: u64 = 64 * 1024;

/// One sign-in file as it is on disk now: another sign-in rewrites it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Stamp {
    path: PathBuf,
    len: u64,
    modified: Option<SystemTime>,
}

impl Stamp {
    pub(super) fn of(path: PathBuf) -> Option<Stamp> {
        let meta = std::fs::metadata(&path).ok()?;
        Some(Stamp { len: meta.len(), modified: meta.modified().ok(), path })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Lookup {
    Running,
    Done(Option<String>),
}

/// The one Grok lookup: the sign-in it was for and its result. A new sign-in replaces it.
static GROK: Mutex<Option<(Stamp, Lookup)>> = Mutex::new(None);

fn grok_cache() -> std::sync::MutexGuard<'static, Option<(Stamp, Lookup)>> {
    GROK.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// The email `grok whoami` gave for the sign-in now in `store`, if a lookup for it finished.
pub(super) fn grok_email(store: &Path) -> Option<String> {
    let now = Stamp::of(store.join("auth.json"))?;
    match &*grok_cache() {
        Some((stamp, Lookup::Done(email))) if *stamp == now => email.clone(),
        _ => None,
    }
}

/// Claims the lookup for the sign-in `now`: false when one ran or runs for it already.
fn claim_grok(now: &Stamp) -> bool {
    let mut cache = grok_cache();
    if cache.as_ref().is_some_and(|(stamp, _)| stamp == now) {
        return false;
    }
    *cache = Some((now.clone(), Lookup::Running));
    true
}

fn finish_grok(now: &Stamp, email: Option<String>) -> bool {
    let mut cache = grok_cache();
    match &mut *cache {
        Some((stamp, lookup)) if stamp == now => {
            let found = email.is_some();
            *lookup = Lookup::Done(email);
            found
        }
        // Another sign-in replaced the file meanwhile: its own lookup owns the cache.
        _ => false,
    }
}

/// Starts `grok whoami` for the sign-in in `store` unless one ran for it; when it finds an email,
/// the connection state is announced again so Settings shows it. Never waits.
pub(super) fn refresh_grok_later(hub: &Arc<Hub>, cli: Cli, store: PathBuf, home: PathBuf) {
    let hub = hub.clone();
    super::announce::announce_scope().spawn_named("grok whoami", async move {
        let path = store.join("auth.json");
        let Ok(Some(now)) = tokio::task::spawn_blocking(move || Stamp::of(path)).await else {
            return;
        };
        if !claim_grok(&now) {
            return;
        }
        let email = whoami(&cli, &home).await;
        if finish_grok(&now, email) {
            super::announce_later(&hub);
        }
    });
}

async fn whoami(cli: &Cli, home: &Path) -> Option<String> {
    let mut cmd = cli.command(&["whoami", "--format", "json"], home);
    cmd.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let run = async {
        let mut child = cmd.spawn().ok()?;
        let mut out = Vec::new();
        child.stdout.take()?.take(WHOAMI_LIMIT).read_to_end(&mut out).await.ok()?;
        child.wait().await.ok()?.success().then_some(out)
    };
    let out = Zeroizing::new(tokio::time::timeout(WHOAMI_TIMEOUT, run).await.ok()??);
    whoami_email(&out)
}

/// `userInfo.email` of `grok whoami --format json`, when it says the CLI is signed in.
pub(super) fn whoami_email(out: &[u8]) -> Option<String> {
    let value: Value = serde_json::from_slice(out).ok()?;
    if value.get("isAuthenticated").and_then(Value::as_bool) == Some(false) {
        return None;
    }
    let email = value.get("userInfo")?.get("email")?.as_str()?.trim();
    email.contains('@').then(|| email.to_owned())
}

/// Muse Code's sign-in folder: `$XDG_CONFIG_HOME/muse`, else `~/.config/muse`.
pub(super) fn muse_store(cli: &Cli) -> PathBuf {
    cli.var("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| cli.home().join(".config"))
        .join("muse")
}

/// How this daemon runs Muse Code's CLI for its logout: the `muse` program of the `muse-code`
/// harness when it names one, else `muse` on the login PATH. Its own env, as for its sign-in row
/// ([`muse_store`] with no profile env): the logout clears the store that row reads.
pub(crate) fn muse_cli(config: &crate::config::Config) -> Option<Cli> {
    let own = ["muse-code", "muse"].into_iter().filter_map(|id| config.harnesses.get(id)).find_map(
        |profile| {
            let program = profile.argv.first()?;
            (!program.contains("${")
                && Path::new(program).file_name().and_then(|f| f.to_str()) == Some("muse"))
            .then(|| program.clone())
        },
    );
    let program = own.or_else(|| crate::config::which("muse"))?;
    Some(Cli { program, ..Cli::default() })
}

/// Muse Code's own sign-in in `store`: `None` when there is none, else the person's name if it
/// kept one.
pub(super) fn muse_sign_in(store: &Path) -> Option<Option<String>> {
    let text = Zeroizing::new(std::fs::read_to_string(store.join("auth.json")).ok()?);
    let value: Value = serde_json::from_str(&text).ok()?;
    let meta = value.get("providers")?.get("meta")?.as_object()?;
    let nonempty =
        |key: &str| meta.get(key).and_then(Value::as_str).is_some_and(|v| !v.trim().is_empty());
    if !nonempty("mechanism") && !nonempty("obtained_via") {
        return None;
    }
    Some(
        meta.get("user_full_name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .map(str::to_owned),
    )
}

// Shard-gated under acpmux_tests_server for next-acpmux-test-shards.
#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;

    #[test]
    fn whoami_email_reads_user_info_only_when_signed_in() {
        let out = br#"{"status":"authenticated","isAuthenticated":true,"userInfo":{"email":" a@b.co ","userId":1}}"#;
        assert_eq!(whoami_email(out).as_deref(), Some("a@b.co"));
        let signed_out = br#"{"isAuthenticated":false,"userInfo":{"email":"a@b.co"}}"#;
        assert_eq!(whoami_email(signed_out), None);
        assert_eq!(whoami_email(br#"{"userInfo":{"email":"not an email"}}"#), None);
        assert_eq!(whoami_email(b"Not logged in: expired"), None);
    }

    #[test]
    fn grok_cache_runs_one_lookup_per_sign_in() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("auth.json");
        std::fs::write(&file, "{}").unwrap();
        let first = Stamp::of(file.clone()).unwrap();
        assert!(claim_grok(&first));
        assert!(!claim_grok(&first), "a running lookup is not started twice");
        assert_eq!(grok_email(dir.path()), None, "nothing until the lookup finishes");
        assert!(finish_grok(&first, Some("a@b.co".into())));
        assert_eq!(grok_email(dir.path()).as_deref(), Some("a@b.co"));
        assert!(!claim_grok(&first), "a finished lookup is kept for its sign-in");
        // A new sign-in rewrites the file: the old email no longer applies.
        std::fs::write(&file, r#"{"new": true}"#).unwrap();
        assert_eq!(grok_email(dir.path()), None);
        let second = Stamp::of(file).unwrap();
        assert!(claim_grok(&second));
        assert!(!finish_grok(&first, Some("old@b.co".into())), "a stale lookup leaves the cache");
        assert!(!finish_grok(&second, None));
        assert_eq!(grok_email(dir.path()), None);
    }

    #[test]
    fn muse_sign_in_needs_a_meta_login_and_keeps_the_name() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(muse_sign_in(dir.path()), None, "no file");
        let write = |value: serde_json::Value| {
            std::fs::write(dir.path().join("auth.json"), value.to_string()).unwrap();
        };
        write(serde_json::json!({"schema_version": 1, "providers": {}}));
        assert_eq!(muse_sign_in(dir.path()), None, "no meta login");
        write(serde_json::json!({"providers": {"meta": {"mechanism": "", "obtained_via": ""}}}));
        assert_eq!(muse_sign_in(dir.path()), None, "an empty entry is no sign-in");
        write(serde_json::json!({"providers": {"meta": {
            "mechanism": "oauth", "obtained_via": "browser", "user_full_name": " Ada Lovelace "
        }}}));
        assert_eq!(muse_sign_in(dir.path()), Some(Some("Ada Lovelace".into())));
        write(serde_json::json!({"providers": {"meta": {"obtained_via": "browser"}}}));
        assert_eq!(muse_sign_in(dir.path()), Some(None), "signed in, no name kept");
    }
}
