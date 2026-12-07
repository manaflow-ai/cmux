//! The person's own GitHub login on a cmux Cloud machine, carried from their Mac ("Use my GitHub
//! login"; Leo, 2026-11-25: "Convienient beats all. Just make good ui for it so people flow.").
//!
//! The Mac app seals the token of the Mac's own `gh` login to this machine's daemon
//! (`git-host-tokens-v1`, `cmux carrier secrets` `use-github-login`), which writes it to
//! `~/.config/cmux/git-hosts/github.com` (0600, one line): the same folder and checks as the
//! person's GitLab token (`gitlab_cli.rs`). It is never in an env file, argv or a log;
//! `cmux github login forget` on the machine removes the file.
//!
//! git (`cmux github credential`) and `gh` (the image's shim, `cmux github gh --auto`) always ask
//! the cmux GitHub App's short-lived one-repo token first. Only when the App does not cover the
//! repository (`integration.not_found`, `github.not_connected`, or `policy.denied` with reason
//! `owner_not_connected` / `repo_not_granted`) do they fall back to the carried personal login,
//! after one `gh api repos/OWNER/NAME` confirms it reaches the repository. Explicit team policy
//! denials never fall back to the carried login. When neither covers the repository, the note
//! names both.

#![cfg(unix)]

use std::ffi::OsString;
use std::io::Read as _;
use std::path::Path;
use std::time::Duration;

use cmux_tui_util::retry::{Attempt, Patience};
use zeroize::Zeroizing;

use crate::cloud::github::TokenAsk;
use crate::github_cli::{
    GitOp, Minted, Refused, credential_get_with_refusal, first_token, parse_credential_input,
    read_only_note, repo_from,
};

/// The host the carried login is for.
pub const HOST: &str = "github.com";
/// How long the reach check may take.
const PROBE_WAIT: Duration = Duration::from_secs(20);
/// How long `cmux github login check` asks again through a blip (offline for a moment, GitHub
/// busy) before it says GitHub did not answer.
const CHECK_PATIENCE: Duration = Duration::from_secs(30);
/// The store's `gh`, past the image's shim.
const STORE_GH: &str = "/opt/cmux/current/bin/gh";

/// The carried token under `home`, when there is one that passes the file checks. A file that
/// fails them is a note for stderr (never its content).
pub fn token(home: &Path) -> Result<Option<Zeroizing<String>>, String> {
    let Some(path) = crate::gitlab_cli::token_path(home, HOST) else { return Ok(None) };
    crate::gitlab_cli::read_token(&path).map(|token| token.map(Zeroizing::new))
}

/// What the carried login may do in one repository.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reach {
    /// It can push (GitHub's `permissions.push`).
    Write,
    /// It can read, not push.
    Read,
    /// GitHub answered no such repository for it, or the check failed.
    None,
    /// GitHub answered 401: the token was revoked, expired, or replaced on the Mac.
    Rejected,
    /// GitHub answered 403 with `X-GitHub-SSO: required`: the token is not authorized for the
    /// repository's organization (SAML single sign-on).
    Sso,
}

impl Reach {
    /// Whether this covers `op`: a push needs write; a fetch or an unknown operation any reach
    /// (an unknown operation that turns out to be a push is refused by GitHub with its own words).
    pub fn covers(self, op: GitOp) -> bool {
        match op {
            GitOp::Push => self == Self::Write,
            GitOp::Read | GitOp::Unknown => matches!(self, Self::Write | Self::Read),
        }
    }
}

/// The most of a `gh api -i` answer the probe reads (a repository's JSON is a few KB).
const PROBE_READ: u64 = 256 * 1024;

/// `gh api -i repos/REPO` with the carried token, as a [`Reach`]: GitHub's status line and
/// headers say why a token fails (revoked, SSO, no such repository), not only that it did.
pub fn probe(gh: &OsString, token: &str, repo: &str) -> Reach {
    run_gh_i(gh, token, &format!("repos/{repo}")).map_or(Reach::None, |raw| reach_of_response(&raw))
}

/// Why [`run_gh_i`] has no answer: gh could not be run here at all, or it gave nothing in time.
enum GhFailed {
    Missing,
    NoAnswer,
}

/// `gh api -i PATH` with the carried token: the raw answer (headers, blank line, body) once gh
/// finished inside [`PROBE_WAIT`]. gh exits non-zero on a 4xx and still prints it, so the exit
/// status is not read.
fn run_gh_i(gh: &OsString, token: &str, path: &str) -> Result<String, GhFailed> {
    let mut child = cmux_process::Command::new(gh)
        .args(["api", "-i", path])
        .env("GH_TOKEN", token)
        .env("GH_HOST", HOST)
        .env("GH_PROMPT_DISABLED", "1")
        .env("GH_NO_UPDATE_NOTIFIER", "1")
        .env_remove("GITHUB_TOKEN")
        .env_remove("GH_ENTERPRISE_TOKEN")
        .env_remove("GITHUB_ENTERPRISE_TOKEN")
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null())
        .spawn()
        .map_err(|_| GhFailed::Missing)?;
    // The Child is owned here: a drop past the wait ends gh with it, and an unfinished gh is
    // never read (the read would wait for it).
    if !matches!(child.wait_timeout(PROBE_WAIT), Ok(Some(_))) {
        return Err(GhFailed::NoAnswer);
    }
    let mut out = String::new();
    let stdout = child.stdout.take().ok_or(GhFailed::NoAnswer)?;
    stdout.take(PROBE_READ).read_to_string(&mut out).map_err(|_| GhFailed::NoAnswer)?;
    Ok(out)
}

/// A `gh api -i` answer split into status, headers and body.
struct Answer {
    status: u16,
    headers: Vec<(String, String)>,
    body: String,
}

impl Answer {
    fn parse(raw: &str) -> Option<Self> {
        let raw = raw.replace("\r\n", "\n");
        let (head, body) = raw.split_once("\n\n").unwrap_or((raw.as_str(), ""));
        let mut lines = head.lines();
        let status = lines.next()?.split_whitespace().nth(1)?.parse().ok()?;
        let headers = lines
            .filter_map(|l| l.split_once(':'))
            .map(|(k, v)| (k.trim().to_ascii_lowercase(), v.trim().to_owned()))
            .collect();
        Some(Self { status, headers, body: body.to_owned() })
    }

    fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
    }

    fn sso_required(&self) -> bool {
        self.header("x-github-sso").is_some_and(|v| v.starts_with("required"))
    }
}

/// A `gh api -i repos/REPO` answer as a [`Reach`].
pub fn reach_of_response(raw: &str) -> Reach {
    let Some(answer) = Answer::parse(raw) else { return Reach::None };
    match answer.status {
        200..=299 => {
            let push = serde_json::from_str::<serde_json::Value>(&answer.body)
                .ok()
                .and_then(|v| v.pointer("/permissions/push")?.as_bool());
            if push == Some(true) { Reach::Write } else { Reach::Read }
        }
        401 => Reach::Rejected,
        403 if answer.sso_required() => Reach::Sso,
        _ => Reach::None,
    }
}

/// The probe's exit and output as a [`Reach`] (the older `--jq .permissions.push` form).
pub fn reach_of(ok: bool, out: &str) -> Reach {
    match (ok, out.trim()) {
        (true, "true") => Reach::Write,
        (true, _) => Reach::Read,
        (false, _) => Reach::None,
    }
}

/// What the carried login is, on GitHub's side, from `GET /user`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Health {
    /// GitHub accepts it. `scopes` is a classic token's `X-OAuth-Scopes` (a fine-grained token
    /// sends none).
    Active { login: String, scopes: Option<Vec<String>> },
    /// GitHub answered 401: revoked, expired, or replaced on the Mac.
    Rejected,
    /// No usable answer (offline, gh missing, GitHub busy).
    Unknown,
}

/// A `gh api -i user` answer as a [`Health`].
pub fn health_of(raw: &str) -> Health {
    let Some(answer) = Answer::parse(raw) else { return Health::Unknown };
    match answer.status {
        200..=299 => {
            let login = serde_json::from_str::<serde_json::Value>(&answer.body)
                .ok()
                .and_then(|v| v.get("login")?.as_str().map(str::to_owned))
                .unwrap_or_default();
            let scopes = answer.header("x-oauth-scopes").map(|v| {
                v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned).collect()
            });
            Health::Active { login, scopes }
        }
        401 => Health::Rejected,
        _ => Health::Unknown,
    }
}

/// The next step for a token GitHub rejects, one line (the connect rule: every refusal says
/// what to do next).
const REJECTED_NEXT: &str = "sign in to GitHub again on your Mac (`gh auth login`) and start a new chat on this machine, or run `cmux github login forget` here to use the cmux GitHub App";

/// The gh the probe runs: the store's, past the shim, else `gh` on PATH.
pub fn probe_gh() -> OsString {
    if Path::new(STORE_GH).is_file() { STORE_GH.into() } else { "gh".into() }
}

/// What the carried login could not do, as the note's first sentence (with its next step when
/// the state has one the person can take).
pub fn cannot(reach: Reach, repo: &str) -> String {
    match reach {
        Reach::Read => format!("your GitHub login can read {repo} but not push to it."),
        Reach::Rejected => format!(
            "GitHub rejected your GitHub login on this machine (revoked, expired or replaced): {REJECTED_NEXT}."
        ),
        // retry-prompt-ok: the person authorizes the login for the organization's single sign-on
        // first; the same push is refused until then.
        Reach::Sso => format!(
            "your GitHub login is not authorized for the single sign-on of the organization that owns {repo}: authorize it there in your GitHub settings (Applications, GitHub CLI), then try again."
        ),
        Reach::Write | Reach::None => format!("your GitHub login can't reach {repo}."),
    }
}

/// The carried token and the probe that says how far it reaches a repository.
pub type OwnLogin<'a> = (&'a str, &'a mut dyn FnMut(&str) -> Reach);

/// Whether a refusal from the cmux GitHub App means the App does not cover this
/// repository, so a carried personal GitHub login may serve as a fallback.
///
/// Explicit team policy denials (`repo_not_allowed`, `workflows_not_allowed`,
/// `permissions_not_granted`, `connection_other_owner`), auth/SSO refusals
/// (`auth.sso_required`, `auth.forbidden`, `auth.required`, `auth.refused`,
/// `vm.unbound`), and bare `policy.denied` without a coverage reason never fall
/// back: team policy always wins over a carried personal login.
pub fn app_does_not_cover(refused: &Refused) -> bool {
    match refused.code.as_str() {
        "integration.not_found" | "github.not_connected" => true,
        "policy.denied" => matches!(
            refused.reason.as_deref(),
            Some("owner_not_connected" | "repo_not_granted")
        ),
        _ => false,
    }
}

/// `credential get` with the cmux GitHub App first, falling back to the carried
/// personal login only when the App does not cover the repository
/// ([`app_does_not_cover`]). `own` is the carried token and its probe; `ask`
/// mints the cmux GitHub App's token, as [`crate::github_cli::credential_get`] does.
pub fn credential_get_own_first(
    input: &str,
    op: GitOp,
    workflows: bool,
    own: Option<OwnLogin<'_>>,
    ask: &mut dyn FnMut(&TokenAsk) -> Result<Minted, Refused>,
) -> (String, Option<String>) {
    let (out, app_note, refused) = credential_get_with_refusal(input, op, workflows, ask);
    if !out.is_empty() {
        return (out, app_note);
    }
    if !refused.as_ref().is_some_and(app_does_not_cover) {
        return (out, app_note);
    }
    let desc = parse_credential_input(input);
    let field = |k: &str| desc.get(k).and_then(serde_json::Value::as_str).unwrap_or("");
    let repo = (field("protocol") == "https" && field("host").eq_ignore_ascii_case(HOST))
        .then(|| repo_from(field("path")))
        .flatten();
    let (Some((token, probe)), Some(repo)) = (own, repo) else {
        return (out, app_note);
    };
    let reach = probe(&repo);
    if reach.covers(op) {
        return (format!("username=x-access-token\npassword={token}\n"), None);
    }
    let first = cannot(reach, &repo);
    let rest = app_note.map_or_else(String::new, |note| format!(" The cmux GitHub App: {note}"));
    (String::new(), Some(format!("{first}{rest}")))
}

/// Which token `gh --auto` runs with for one repository: the cmux GitHub App
/// first, falling back to the carried personal login only when the App does not
/// cover the repository ([`app_does_not_cover`]).
#[derive(Debug, PartialEq, Eq)]
pub enum GhAutoToken {
    /// Use the cmux GitHub App's minted token (with an optional read-only note).
    App { token: String, note: Option<String> },
    /// Fall back to the carried personal GitHub login (with an optional note).
    Own { token: String, note: Option<String> },
    /// Run `gh` without a token, after printing `note` to stderr.
    Untokened { note: String },
}

fn gh_untokened_note(repo: &str, e: &Refused) -> String {
    match e.explain(repo) {
        (what, Some(fix)) => format!("{what} gh runs without one. {fix} {}", e.tag()),
        (what, None) => format!("{what} gh runs without one. {}", e.tag()),
    }
}

/// Resolve which token `gh --auto` uses for `repo`: asks the cmux GitHub App
/// first (`first_token`), and falls back to `own` only when the App refuses
/// with [`app_does_not_cover`]. Explicit team policy denials never fall back.
pub fn resolve_gh_auto_token(
    repo: &str,
    reads_only: bool,
    asks: &[TokenAsk],
    own: Option<OwnLogin<'_>>,
    ask: &mut dyn FnMut(&TokenAsk) -> Result<Minted, Refused>,
) -> GhAutoToken {
    match first_token(asks, ask) {
        Ok((minted, wider)) => GhAutoToken::App {
            token: minted.token,
            note: wider.map(|w| read_only_note(repo, &w)),
        },
        Err(e) => {
            if !app_does_not_cover(&e) {
                return GhAutoToken::Untokened { note: gh_untokened_note(repo, &e) };
            }
            let Some((token, probe)) = own else {
                return GhAutoToken::Untokened { note: gh_untokened_note(repo, &e) };
            };
            let reach = probe(repo);
            match reach {
                Reach::Write => GhAutoToken::Own { token: token.to_owned(), note: None },
                Reach::Read => {
                    let note = if reads_only {
                        None
                    } else {
                        Some(format!(
                            "the cmux GitHub App does not cover {repo}; gh runs with your GitHub login, which can read it but not push to it."
                        ))
                    };
                    GhAutoToken::Own { token: token.to_owned(), note }
                }
                Reach::None | Reach::Rejected | Reach::Sso => {
                    let first = cannot(reach, repo);
                    GhAutoToken::Untokened {
                        note: format!(
                            "{first} The cmux GitHub App: {}",
                            gh_untokened_note(repo, &e)
                        ),
                    }
                }
            }
        }
    }
}

/// `cmux github login [status|forget]` on the machine: whether a carried login is here, or remove
/// it (the person's own revoke on this one machine; Settings > Machines' Use My GitHub Login on
/// Cloud Machines stops new carries). Never prints the token.
pub fn login_command(args: &[String]) -> u8 {
    let Some(home) =
        std::env::var_os("HOME").filter(|h| !h.is_empty()).map(std::path::PathBuf::from)
    else {
        eprintln!("cmux github login: HOME is not set");
        return 1;
    };
    match args.first().map(String::as_str) {
        None | Some("status") => match token(&home) {
            Ok(Some(_)) => {
                println!(
                    "your GitHub login is on this machine (fallback when the cmux GitHub App does not cover a repository)"
                );
                0
            }
            Ok(None) => {
                println!(
                    "no carried GitHub login on this machine (git and gh use the cmux GitHub App)"
                );
                0
            }
            Err(note) => {
                eprintln!("cmux github login: {note}");
                1
            }
        },
        Some("forget") => match forget(&home) {
            Ok(true) => {
                println!("removed your GitHub login from this machine");
                0
            }
            Ok(false) => {
                println!("no carried GitHub login on this machine");
                0
            }
            Err(e) => {
                eprintln!("cmux github login: cannot remove it: {e}");
                1
            }
        },
        Some("check") => check(&home),
        Some(other) => {
            eprintln!("cmux github login: unknown verb {other}; use status, check or forget");
            2
        }
    }
}

/// `cmux github login check`: asks GitHub whether the carried login still works, and says the next
/// step when it does not (0 works, 3 rejected, 4 no answer, 1 no login, unreadable or no gh).
fn check(home: &Path) -> u8 {
    let token = match token(home) {
        Ok(Some(token)) => token,
        Ok(None) => {
            println!(
                "no carried GitHub login on this machine (git and gh use the cmux GitHub App)"
            );
            return 1;
        }
        Err(note) => {
            eprintln!("cmux github login: {note}");
            return 1;
        }
    };
    // No answer is asked again inside CHECK_PATIENCE, so the check answers instead of telling the
    // person to run it again (Leo, 2026-11-22: "vacuous decisions like that should be just done").
    // A gh that cannot run here is never asked again: no later try could pass.
    let started = std::time::Instant::now();
    let health = Patience::new("GitHub to answer", CHECK_PATIENCE).run(|| {
        match run_gh_i(&probe_gh(), &token, "user").map(|raw| health_of(&raw)) {
            Ok(Health::Unknown) | Err(GhFailed::NoAnswer) => {
                Err(Attempt::Retry(GhFailed::NoAnswer))
            }
            Err(GhFailed::Missing) => Err(Attempt::Fail(GhFailed::Missing)),
            Ok(known) => Ok(known),
        }
    });
    let health = match health {
        Ok(health) => health,
        Err(GhFailed::Missing) => {
            println!("cannot run gh on this machine to check the carried login");
            return 1;
        }
        Err(GhFailed::NoAnswer) => Health::Unknown,
    };
    match health {
        Health::Active { login, scopes } => {
            let who = if login.is_empty() {
                "your GitHub login".to_owned()
            } else {
                format!("GitHub login {login}")
            };
            println!("{who} works on this machine");
            if let Some(s) = scopes.filter(|s| !s.iter().any(|s| s == "repo")) {
                println!(
                    "its scopes ({}) leave out `repo`: pushes to private repositories use the cmux GitHub App",
                    s.join(", ")
                );
            }
            0
        }
        Health::Rejected => {
            println!(
                "GitHub rejected the carried login (revoked, expired or replaced): {REJECTED_NEXT}"
            );
            3
        }
        Health::Unknown => {
            println!(
                "GitHub did not answer the check of the carried login in {} s (offline, or GitHub is busy)",
                started.elapsed().as_secs()
            );
            4
        }
    }
}

/// Remove the carried login under `home`; whether there was one.
pub fn forget(home: &Path) -> std::io::Result<bool> {
    let Some(path) = crate::gitlab_cli::token_path(home, HOST) else { return Ok(false) };
    match std::fs::remove_file(path) {
        Ok(()) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

#[cfg(test)]
#[path = "github_own_login_tests.rs"]
mod tests;
