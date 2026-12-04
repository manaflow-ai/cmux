//! The owner's sign-in for Auto mode's calls: the cmux app mints a short-lived token for the
//! signed-in person (`cmux --json auth token`, the way `hosted_mcp.rs` gets its token), and the
//! token goes only to the cmux API that issued it.
//!
//! A token is kept until shortly before it expires, and a refusal is kept for a short while, so
//! renewals of many chats ask the app once. The app is asked in a task of its own: a call that
//! gives up waiting does not stop the ask, and the next call finds its answer.

use std::ffi::OsString;
use std::future::Future;
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use cmux_cloud_api::auto_sessions::{OwnerSignIn, SignedIn};
use cmux_cloud_client::backend::Backend;
use cmux_cloud_environment::Environment;
use tokio::sync::Mutex;

/// How long the app may take to answer.
const MINT_TIMEOUT: Duration = Duration::from_secs(35);

/// A token is asked for again this long before it expires.
const REFRESH_EARLY: Duration = Duration::from_secs(60);

/// How long a refusal is kept before the app is asked again: an app that did not answer.
const REFUSED_FOR: Duration = Duration::from_secs(20);

/// How long a quick "not signed in" is kept. The app answers it at once, and right after it
/// starts it is often still trading its stored sign-in for a token: 20 s held a refusal past
/// the sign-in (chat-move readback passes 4 and 5, runs 46320921323 and 46331554035, whose
/// first move came within a second of the copy's token).
const SIGNED_OUT_FOR: Duration = Duration::from_secs(2);

/// The most the CLI's answer may be.
const MAX_ANSWER: usize = 64 << 10;

/// What the app last said, and until when it stands.
#[derive(Clone)]
struct Held {
    answer: Result<SignedIn, String>,
    until: Instant,
}

/// The person's sign-in, asked of the cmux app through the `cmux` CLI. A clone shares what
/// the app last said.
#[derive(Clone)]
pub(super) struct AppSignIn {
    cmux: OsString,
    /// Whether this daemon is a DEV build's own (it runs from inside that app's bundle).
    dev_build: bool,
    held: Arc<Mutex<Option<Held>>>,
    /// Owns the tasks that ask the app.
    scope: Arc<cmux_scope::Scope>,
}

impl AppSignIn {
    /// The CLI from this process's environment (`CMUX_BIN`, else the app's bundled CLI, else `cmux` on the PATH). `scope`
    /// owns the tasks that ask it.
    pub fn from_env(scope: cmux_scope::Scope) -> AppSignIn {
        let cmux: OsString = crate::login_env::cmux_cli();
        let dev_build = std::env::current_exe().is_ok_and(|exe| crate::daemon::in_dev_bundle(&exe));
        AppSignIn { cmux, dev_build, held: Arc::new(Mutex::new(None)), scope: Arc::new(scope) }
    }
}

/// The cmux API a token may go to: one of cmux's own, named by the token's issuer. A pull
/// request's preview of the API (`cmux-api-preview-<n>`, which signs in as development does)
/// is one of them: it is how a change to the store is tried before it lands. So is a DEV
/// build's own backend (one tag's stack on the dev VM, by its tailnet or public origin), for a
/// daemon that is a DEV build's own (`dev_build`): the app takes such a backend from no other
/// bundle. Nothing else is: not a loopback address, and not a tailnet one outside a DEV build.
fn api_of(issuer: &str, dev_build: bool) -> Option<String> {
    let issuer = issuer.trim().trim_end_matches('/');
    let own = [Backend::Production, Backend::Staging, Backend::Development]
        .into_iter()
        .map(Backend::owner_api)
        .find(|api| api.trim_end_matches('/') == issuer);
    if let Some(api) = own {
        return Some(api.to_owned());
    }
    // An origin, never an environment's bare name (`preview-42`), which `parse` also reads.
    if !issuer.starts_with("https://") {
        return None;
    }
    match Environment::parse(issuer) {
        Ok(preview @ Environment::Preview(_)) => Some(preview.configuration().api_origin),
        Ok(Environment::Tailnet(origin)) if dev_build => Some(origin),
        _ => None,
    }
}

/// The app's `auth.token` answer as the CLI prints it.
fn parse(stdout: &[u8], now: Instant, dev_build: bool) -> Held {
    #[derive(serde::Deserialize)]
    struct Answer {
        #[serde(default)]
        access_token: Option<String>,
        #[serde(default)]
        expires_in: Option<f64>,
        #[serde(default)]
        api_origin: Option<String>,
        #[serde(default)]
        team: Option<String>,
    }
    let refused = |why: &str| Held { answer: Err(why.to_owned()), until: now + REFUSED_FOR };
    let Ok(answer) = serde_json::from_slice::<Answer>(stdout) else {
        return refused("cmux could not get a sign-in token");
    };
    let token = answer.access_token.unwrap_or_default();
    if token.is_empty() || token.len() > 16_384 || !token.bytes().all(|b| b.is_ascii_graphic()) {
        return refused("cmux could not get a sign-in token");
    }
    let Some(api) = api_of(&answer.api_origin.unwrap_or_default(), dev_build) else {
        return refused("this cmux sign-in is for a cmux Cloud that has no Auto mode");
    };
    // No expiry said: the app's tokens last ten minutes.
    let lifetime = answer
        .expires_in
        .filter(|seconds| seconds.is_finite() && *seconds >= 0.0)
        .map_or(Duration::from_secs(600), |seconds| Duration::from_secs_f64(seconds.min(86_400.0)));
    let team = answer.team.filter(|team| !team.trim().is_empty());
    Held {
        answer: Ok(SignedIn { api, credential: token, team }),
        until: now + lifetime.saturating_sub(REFRESH_EARLY),
    }
}

/// What the CLI is asked: a token for the team the app makes and lists this Mac's Cloud machines
/// in (`--machine-routes`), never the app's active team. Auto's store finds the person's Cloud
/// machine in the token's team: with the active team, an account whose active team is not its
/// personal one had none, and every move to Cloud was refused `auto.no_machine` (chat-move
/// readback, run 46827880157: the active team had 0 machines, the personal team 18).
pub(super) const MINT_ARGS: [&str; 4] = ["--json", "auth", "token", "--machine-routes"];

/// The ask of a CLI before `--machine-routes`, which refuses that flag as a usage error.
pub(super) const MINT_ARGS_PLAIN: [&str; 3] = ["--json", "auth", "token"];

/// The exit code of a CLI usage error (an older CLI that does not know `--machine-routes`).
const USAGE_EXIT: i32 = 2;

/// Runs `cmux --json auth token --machine-routes` (an older CLI: without the flag) and reads its answer.
async fn mint(cmux: &OsString, dev_build: bool) -> Held {
    let refused =
        |why: &str| Held { answer: Err(why.to_owned()), until: Instant::now() + REFUSED_FOR };
    let ask = |args: &'static [&'static str]| {
        tokio::process::Command::new(cmux)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .output()
    };
    let run = async {
        let first = ask(&MINT_ARGS).await?;
        if first.status.code() == Some(USAGE_EXIT) {
            return ask(&MINT_ARGS_PLAIN).await;
        }
        Ok(first)
    };
    match tokio::time::timeout(MINT_TIMEOUT, run).await {
        Err(_) => refused("the cmux app did not answer the sign-in request"),
        Ok(Err(_)) => refused("the cmux app is not reachable to sign the request"),
        Ok(Ok(output)) if !output.status.success() || output.stdout.len() > MAX_ANSWER => Held {
            answer: Err("cmux is not signed in".to_owned()),
            until: Instant::now() + SIGNED_OUT_FOR,
        },
        Ok(Ok(output)) => parse(&output.stdout, Instant::now(), dev_build),
    }
}

impl OwnerSignIn for AppSignIn {
    fn sign_in(&self) -> impl Future<Output = Result<SignedIn, String>> + Send {
        let (held, cmux, scope) = (self.held.clone(), self.cmux.clone(), self.scope.clone());
        let dev_build = self.dev_build;
        async move {
            let mut slot = held.lock_owned().await;
            if let Some(known) = slot.as_ref().filter(|known| Instant::now() < known.until) {
                return known.answer.clone();
            }
            // In a task of its own, which keeps the slot: a caller that stops waiting leaves
            // the ask running, and whoever comes next waits for it.
            let asking = scope.spawn_named("auto-session sign-in", async move {
                let fresh = mint(&cmux, dev_build).await;
                let answer = fresh.answer.clone();
                *slot = Some(fresh);
                answer
            });
            asking.await.map_err(|error| error.to_string())?
        }
    }

    fn refused(&self, credential: &str) {
        // A slot that is busy is being asked for a new token already.
        if let Ok(mut slot) = self.held.try_lock()
            && slot.as_ref().is_some_and(|known| {
                known.answer.as_ref().is_ok_and(|s| s.credential == credential)
            })
        {
            *slot = None;
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "sign_in_tests.rs"]
mod tests;
