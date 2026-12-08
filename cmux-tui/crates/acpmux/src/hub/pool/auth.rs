//! The credential fingerprint and the account a pooled session starts
//! under. A pooled session read its login when it started; if the login
//! changed since (a logout, a new account, a new API key), the pool key no
//! longer matches and the entry is discarded rather than serve a session
//! under the old account.
//!
//! The fingerprint names the account, not the token, where the file says
//! which account it is: an OAuth token refresh rewrites the file without
//! changing the account, and the harness refreshes its own tokens. Token
//! files with no account field count by presence (a logout removes them). Values are
//! hashed in memory and never stored or logged.
//!
//! Where the harness sends its requests counts too: a pooled Claude started before
//! `~/.claude/settings.json` pointed it at another endpoint, or before the person chose their own
//! sign-in over the team's model plane (`codex_cloud_auth::CHOICE_DIR`), keeps the route it
//! started with (`hub/spawn.rs` decides team mode once, at spawn). Served later, it answered from
//! the old route: the cloud journey's stub chat got no reply, or a real model's (9 of 9 runs from
//! 2026-11-26 00:20Z). So the endpoint env, Claude's settings keys that move the endpoint or the
//! credential, and the own-or-team choice are in the fingerprint. Codex's `config.toml` is the same
//! for Codex: its provider (`model_provider`, a profile's, the `model_providers` tables,
//! `chatgpt_base_url`) is read once at start, so a Codex warmed on the image's `cmux` provider and
//! served after the cloud journey pointed `config.toml` at its stub ran on the old route: "Missing
//! environment variable: `OPENAI_API_KEY`." or the team gateway, never the stub (cloud-journey-prod
//! Codex stub leg, runs 45907662413, 45904569663, 2026-11-26).
//!
//! So is the image's machine kind (`/etc/cmux/vm-kind`): the image launcher (`agent-auth.sh`) runs
//! every agent in team mode while it reads anything but `owner`, and a cloned machine's boot resets
//! it to `team` until the control plane's sync says `owner`. A Claude warmed in that window started
//! on the team's route and, served after the flip, answered the cloud journey's stub chat with the
//! team route's "No cmux inference gateway is online" (run 45952559474, 2026-11-27).
//!
//! So are the person's user-wide instructions the harness reads once at start: Claude's
//! `CLAUDE.md`, `skills/`, `agents/` and `commands/` under its config folder, Codex's `AGENTS.md`,
//! Gemini's `GEMINI.md`. A Cloud spare warms its agents (`warm-home`) before the person claims it,
//! and the person's carried files land only after the claim, when `agent-session-start` pulls the
//! agent home (cmux-tui-core `agent_session_home_pull.rs`) and then sends `session/new`. A pooled
//! Claude warmed before that pull started without the person's `CLAUDE.md` and skills and, served
//! after it, would answer the whole chat without them. With those files in the fingerprint, the
//! pull moves the key and the chat starts on a harness that read them.

use std::collections::BTreeMap;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "auth_tests.rs"]
mod tests;

/// Env keys that carry credentials or point a harness at another login.
const AUTH_ENV: &[&str] = &[
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "ANTHROPIC_BASE_URL",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_CONFIG_DIR",
    "OPENAI_API_KEY",
    "CODEX_API_KEY",
    "CODEX_HOME",
    "XDG_DATA_HOME",
    "OPENCODE_CONFIG",
    "GEMINI_API_KEY",
    "GEMINI_CLI_HOME",
    // Antigravity's store (`agent_login.rs` `Cli::store`) and pi's (`PI_CODING_AGENT_DIR` or
    // `~/.pi/agent`): a moved store is another login, never the pooled session of the old one.
    "GEMINI_HOME",
    "PI_CODING_AGENT_DIR",
    "GOOGLE_API_KEY",
    "XAI_API_KEY",
    "GROK_HOME",
];

/// Env keys that say where a harness sends its requests, and the own-or-team pins
/// (`claude_cloud_auth.rs`, `provider_cloud_auth.rs`). A route, not a login, so not in
/// [`AUTH_ENV`] (whose keys each name an owner family, `agent/foreign_login.rs`).
const ROUTE_ENV: &[&str] = &[
    "ANTHROPIC_BASE_URL",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
    "OPENAI_BASE_URL",
    "GOOGLE_GEMINI_BASE_URL",
    "GROK_MODELS_BASE_URL",
    "GROK_XAI_API_BASE_URL",
    "CMUX_CLAUDE_AUTH",
    "CMUX_CODEX_AUTH",
    "CMUX_GEMINI_AUTH",
    "CMUX_GROK_AUTH",
    "CMUX_ANTIGRAVITY_AUTH",
    // Where Antigravity's and pi's logins live (their login files below): a folder, not a
    // login of its own, so not in [`AUTH_ENV`].
    "GEMINI_HOME",
    "PI_CODING_AGENT_DIR",
];

/// The `~/.claude/settings.json` keys that move Claude's endpoint or credential: these `env`
/// entries and the credential helpers (`claude_cloud_auth.rs` reads the same to keep own mode).
const CLAUDE_SETTINGS_ENV: &[&str] = &[
    "ANTHROPIC_BASE_URL",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
];
const CLAUDE_SETTINGS_HELPERS: &[&str] = &["apiKeyHelper", "awsCredentialExport", "awsAuthRefresh"];

/// The root `config.toml` keys that move Codex's endpoint or credential.
const CODEX_CONFIG_ROUTE: &[&str] =
    &["model_provider", "profile", "chatgpt_base_url", "openai_base_url", "forced_login_method"];

/// Where one family keeps its login, and how to read the account from it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Reader {
    /// `~/.claude.json`: OAuth account/organization and a saved `primaryApiKey`.
    ClaudeAccount,
    /// Claude Code's `settings.json`: the login and endpoint its `env` sets (`ANTHROPIC_API_KEY` from
    /// `agent_login`'s api_key, an `ANTHROPIC_BASE_URL` gateway) and its `apiKeyHelper`. Claude reads
    /// them at start, so a spare started before they changed talks to the old endpoint or login (a
    /// Cloud machine pointed at a model gateway got a 401 from the spare warmed a moment before).
    /// Reads the keys in [`CLAUDE_SETTINGS_ENV`] and [`CLAUDE_SETTINGS_HELPERS`]. Not an account: it
    /// changes the key, never the account fingerprint.
    ClaudeSettings,
    /// Codex `auth.json`: `auth_mode`, `tokens.account_id`, `OPENAI_API_KEY`.
    CodexAuth,
    /// Codex `config.toml`: the keys that move its endpoint or credential ([`CODEX_CONFIG_ROUTE`],
    /// the `model_providers` tables, each profile's `model_provider`). A route, not an account; a
    /// model pick or any other setting keeps the session.
    CodexConfig,
    /// OpenCode `auth.json`: each provider's type, account and key.
    OpencodeAuth,
    /// Gemini CLI `google_accounts.json`: the signed-in Google account (`active`).
    GeminiAccounts,
    /// grok's `auth.json`: the account fields it carries (never its tokens), so a token refresh keeps
    /// the session and another account does not.
    GrokAuth,
    /// No account field (token files): present or not.
    Stat,
    /// The agent's file in `codex_cloud_auth::CHOICE_DIR`: `own` or `team`. A route, not an account.
    Choice,
    /// The image's machine kind ([`KIND_FILE`]): `owner` lets the image launcher run an agent on
    /// its own login; any other kind runs it on the team's route. A route, not an account.
    Kind,
    /// A user-wide instructions file the harness reads once at start (`CLAUDE.md`, `AGENTS.md`,
    /// `GEMINI.md`): its bytes, so any edit counts. Not an account.
    Instructions,
    /// A folder of user-wide instructions the harness reads at start (Claude's `skills/`, `agents/`,
    /// `commands/`): each entry's path, size and modification time, at most [`TREE_MAX`] entries.
    /// Not an account.
    Tree,
}

/// Most entries one [`Reader::Tree`] folder hashes; past it the count stands for the rest.
const TREE_MAX: usize = 2048;

/// The image's machine kind, under the root (`/` outside tests).
const KIND_FILE: &str = "etc/cmux/vm-kind";

impl Reader {
    /// Whether the file names the account the session runs under (the fingerprint's account
    /// part), rather than counting by presence or naming a route.
    fn names_account(self) -> bool {
        !matches!(
            self,
            Reader::Stat
                | Reader::ClaudeSettings
                | Reader::CodexConfig
                | Reader::Choice
                | Reader::Kind
                | Reader::Instructions
                | Reader::Tree
        )
    }
}

fn files(
    family: &str,
    env: &dyn Fn(&str) -> Option<String>,
    home: &Path,
    root: &Path,
) -> Vec<(PathBuf, Reader)> {
    let home = env("HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.to_path_buf());
    let mut files = login_files(family, env, &home);
    if !files.is_empty() {
        // The image's own-or-team choice (`agent_login.rs` `choose_own`, `cr use`).
        files.push((home.join(crate::codex_cloud_auth::CHOICE_DIR).join(family), Reader::Choice));
        // The image launcher's own-or-team gate, read at each launch.
        files.push((root.join(KIND_FILE), Reader::Kind));
    }
    files
}

fn login_files(
    family: &str,
    env: &dyn Fn(&str) -> Option<String>,
    home: &Path,
) -> Vec<(PathBuf, Reader)> {
    let home = home.to_path_buf();
    match family {
        "claude" => {
            let dir = env("CLAUDE_CONFIG_DIR").filter(|value| !value.is_empty()).map(PathBuf::from);
            let account = match &dir {
                Some(d) => d.join(".claude.json"),
                None => home.join(".claude.json"),
            };
            let dir = dir.unwrap_or_else(|| home.join(".claude"));
            vec![
                (account, Reader::ClaudeAccount),
                (dir.join(".credentials.json"), Reader::Stat),
                (dir.join("settings.json"), Reader::ClaudeSettings),
                (dir.join("CLAUDE.md"), Reader::Instructions),
                (dir.join("skills"), Reader::Tree),
                (dir.join("agents"), Reader::Tree),
                (dir.join("commands"), Reader::Tree),
            ]
        }
        "codex" => {
            let dir = env("CODEX_HOME")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".codex"));
            vec![
                (dir.join("auth.json"), Reader::CodexAuth),
                (dir.join("config.toml"), Reader::CodexConfig),
                (dir.join("AGENTS.md"), Reader::Instructions),
            ]
        }
        "opencode" | "opencode-v2" => {
            let data = env("XDG_DATA_HOME")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .filter(|path| path.is_absolute())
                .unwrap_or_else(|| home.join(".local/share"));
            vec![(data.join("opencode/auth.json"), Reader::OpencodeAuth)]
        }
        "gemini" => {
            // Gemini CLI reads `GEMINI_CLI_HOME` as its home: the login is under its `.gemini`.
            let dir = env("GEMINI_CLI_HOME")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.clone())
                .join(".gemini");
            vec![
                (dir.join("google_accounts.json"), Reader::GeminiAccounts),
                (dir.join("oauth_creds.json"), Reader::Stat),
                (dir.join("GEMINI.md"), Reader::Instructions),
            ]
        }
        "antigravity" => {
            // Antigravity CLI (`agy`): its login lives in `GEMINI_HOME` (else `~/.gemini`), as
            // `agent_login` signs it in. Presence only, as Claude's token file: a refresh must
            // not end the spare, but a spare warmed while signed out must not outlive a sign-in
            // (its first turn then failed with "Authentication required" again).
            let dir = env("GEMINI_HOME")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".gemini"));
            vec![
                (dir.join("antigravity-acp/acp_token.json"), Reader::Stat),
                (dir.join("antigravity-cli/antigravity-oauth-token"), Reader::Stat),
                (dir.join(".env"), Reader::Stat),
                (dir.join("GEMINI.md"), Reader::Instructions),
            ]
        }
        "pi" => {
            // pi keeps its provider logins in `<PI_CODING_AGENT_DIR or ~/.pi/agent>/auth.json`.
            let dir = env("PI_CODING_AGENT_DIR")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".pi/agent"));
            vec![(dir.join("auth.json"), Reader::Stat)]
        }
        "grok" => {
            // xAI's grok CLI: `GROK_HOME` is its `~/.grok`; `grok login` writes `auth.json`.
            let dir = env("GROK_HOME")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".grok"));
            vec![(dir.join("auth.json"), Reader::GrokAuth)]
        }
        "antigravity" => {
            // `agy` keeps its login under `GEMINI_HOME` or `~/.gemini` (`agent_login.rs`
            // `signed_in_at`); its CLI token stays under `~/.gemini` whatever `GEMINI_HOME` says.
            let dir = env("GEMINI_HOME")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".gemini"));
            vec![
                (dir.join("antigravity-acp/acp_token.json"), Reader::Stat),
                (home.join(".gemini/antigravity-cli/antigravity-oauth-token"), Reader::Stat),
                (dir.join(".env"), Reader::Stat),
            ]
        }
        "pi" => {
            // pi's `auth.json`, one entry per provider (`harness_health/agent_files.rs`).
            let dir = env("PI_CODING_AGENT_DIR")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".pi/agent"));
            vec![(dir.join("auth.json"), Reader::Stat)]
        }
        _ => vec![],
    }
}

/// A parse of a file modified more recently than this is not cached.
const RACY_WINDOW: std::time::Duration = std::time::Duration::from_secs(2);

/// Reads stay off the switch path when nothing changed: a file is parsed
/// again only when its size or modification time moved.
#[derive(Default)]
pub struct AuthCache {
    parsed: Mutex<BTreeMap<PathBuf, (u64, Option<SystemTime>, u64)>>,
}

impl AuthCache {
    /// The fingerprints for a harness of `family` whose spawn env is
    /// `profile_env` (profile env over the daemon's own): (credentials and
    /// env, account). The account part is None when no login file names one.
    pub fn fingerprint(
        &self,
        family: &str,
        profile_env: &BTreeMap<String, String>,
    ) -> (String, Option<String>) {
        let env = |k: &str| {
            profile_env
                .get(k)
                .cloned()
                .or_else(|| std::env::var(k).ok())
                .or_else(|| crate::login_env::allowed_var(k))
        };
        let home = dirs::home_dir().unwrap_or_default();
        self.fingerprint_with(family, &env, &home)
    }

    fn fingerprint_with(
        &self,
        family: &str,
        env: &dyn Fn(&str) -> Option<String>,
        home: &Path,
    ) -> (String, Option<String>) {
        self.fingerprint_in(family, env, home, Path::new("/"))
    }

    /// [`Self::fingerprint_with`] with the machine's files ([`KIND_FILE`]) under `root`.
    fn fingerprint_in(
        &self,
        family: &str,
        env: &dyn Fn(&str) -> Option<String>,
        home: &Path,
        root: &Path,
    ) -> (String, Option<String>) {
        let mut h = std::collections::hash_map::DefaultHasher::new();
        let mut account = std::collections::hash_map::DefaultHasher::new();
        let mut named = false;
        family.hash(&mut h);
        for k in AUTH_ENV.iter().chain(ROUTE_ENV) {
            (k, env(k)).hash(&mut h);
        }
        for (path, reader) in files(family, env, home, root) {
            path.hash(&mut h);
            let part = self.file_part(&path, reader);
            part.hash(&mut h);
            if reader.names_account() && part != 0 {
                named = true;
                part.hash(&mut account);
            }
        }
        (format!("{:016x}", h.finish()), named.then(|| format!("{:016x}", account.finish())))
    }

    fn file_part(&self, path: &Path, reader: Reader) -> u64 {
        if reader == Reader::Tree {
            return tree_part(path);
        }
        let Ok(md) = std::fs::metadata(path) else { return 0 };
        let (len, mtime) = (md.len(), md.modified().ok());
        if reader == Reader::Stat {
            // Present or not: the harness rewrites it on every token refresh,
            // which must not discard its own pooled session; the account
            // lives in a file the reader names.
            return 1;
        }
        let cached = self.parsed.lock().unwrap_or_else(|e| e.into_inner()).get(path).copied();
        if let Some((l, m, part)) = cached
            && l == len
            && m == mtime
        {
            return part;
        }
        let part = std::fs::read(path).map(|bytes| account_part(reader, &bytes)).unwrap_or(0);
        // A file written within the timestamp's resolution of this read may
        // change again with the same size and mtime: never trust such a
        // parse later (git's racy-entry rule).
        let settled = mtime
            .and_then(|m| SystemTime::now().duration_since(m).ok())
            .is_some_and(|age| age >= RACY_WINDOW);
        if settled {
            let mut parsed = self.parsed.lock().unwrap_or_else(|e| e.into_inner());
            parsed.insert(path.to_owned(), (len, mtime, part));
        }
        part
    }
}

fn account_part(reader: Reader, bytes: &[u8]) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    if matches!(reader, Reader::Choice | Reader::Kind) {
        String::from_utf8_lossy(bytes).trim().hash(&mut h);
        return h.finish() | 1;
    }
    if reader == Reader::CodexConfig {
        codex_config_route(bytes).hash(&mut h);
        return h.finish() | 1;
    }
    if reader == Reader::Instructions {
        bytes.hash(&mut h);
        return h.finish() | 1;
    }
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(bytes) else {
        // Unreadable JSON: the bytes themselves, so any change counts.
        bytes.hash(&mut h);
        return h.finish() | 1;
    };
    let s = |v: &serde_json::Value, p: &str| v.pointer(p).map(|x| x.to_string());
    match reader {
        Reader::ClaudeAccount => {
            (
                s(&v, "/oauthAccount/accountUuid"),
                s(&v, "/oauthAccount/organizationUuid"),
                s(&v, "/primaryApiKey"),
            )
                .hash(&mut h);
        }
        Reader::CodexAuth => {
            (s(&v, "/auth_mode"), s(&v, "/tokens/account_id"), s(&v, "/OPENAI_API_KEY"))
                .hash(&mut h);
        }
        Reader::OpencodeAuth => {
            if let Some(map) = v.as_object() {
                for (provider, entry) in map {
                    (provider, s(entry, "/type"), s(entry, "/accountId"), s(entry, "/key"))
                        .hash(&mut h);
                }
            }
        }
        Reader::GeminiAccounts => s(&v, "/active").hash(&mut h),
        Reader::ClaudeSettings => {
            for k in CLAUDE_SETTINGS_ENV {
                s(&v, &format!("/env/{k}")).hash(&mut h);
            }
            for k in CLAUDE_SETTINGS_HELPERS {
                s(&v, &format!("/{k}")).hash(&mut h);
            }
        }
        Reader::GrokAuth => {
            // Its schema is grok's own: every account-shaped field it has, at the top or one level down.
            const IDS: [&str; 8] = [
                "user_id",
                "userId",
                "account_id",
                "accountId",
                "email",
                "sub",
                "team_id",
                "teamId",
            ];
            let mut ids = Vec::new();
            let mut scan = |o: &serde_json::Map<String, serde_json::Value>, at: &str| {
                for id in IDS {
                    if let Some(x) = o.get(id) {
                        ids.push((at.to_owned(), id, x.to_string()));
                    }
                }
            };
            if let Some(top) = v.as_object() {
                scan(top, "");
                for (k, x) in top {
                    if let Some(inner) = x.as_object() {
                        scan(inner, k);
                    }
                }
            }
            ids.hash(&mut h);
        }
        // Never parsed here (`file_part` counts presence or walks a tree); a choice, a kind, a Codex
        // config and an instructions file are read above.
        Reader::Stat
        | Reader::Choice
        | Reader::Kind
        | Reader::CodexConfig
        | Reader::Instructions
        | Reader::Tree => {}
    }
    h.finish() | 1
}

/// A [`Reader::Tree`] folder: 0 when it is absent, else every entry under it (links not followed)
/// by relative path, size and modification time, sorted, at most [`TREE_MAX`] of them.
fn tree_part(root: &Path) -> u64 {
    if !std::fs::symlink_metadata(root).is_ok_and(|md| md.is_dir()) {
        return 0;
    }
    let mut entries = Vec::new();
    let mut pending = vec![root.to_path_buf()];
    let mut seen = 0usize;
    while let Some(dir) = pending.pop() {
        let Ok(read) = std::fs::read_dir(&dir) else { continue };
        for entry in read.flatten() {
            seen += 1;
            if entries.len() >= TREE_MAX {
                continue;
            }
            let path = entry.path();
            let Ok(md) = entry.metadata() else { continue };
            if md.is_dir() {
                pending.push(path.clone());
            }
            let rel = path.strip_prefix(root).map(Path::to_path_buf).unwrap_or(path);
            entries.push((rel, md.is_dir(), md.len(), md.modified().ok()));
        }
    }
    entries.sort();
    let mut h = std::collections::hash_map::DefaultHasher::new();
    (entries, seen).hash(&mut h);
    h.finish() | 1
}

/// What in Codex's `config.toml` says where it sends (`Reader::CodexConfig`); unparsable TOML is
/// its bytes, so any change counts.
fn codex_config_route(bytes: &[u8]) -> String {
    let Ok(v) = String::from_utf8_lossy(bytes).parse::<toml::Table>() else {
        return format!("unparsed:{}", String::from_utf8_lossy(bytes));
    };
    let mut out = String::new();
    for k in CODEX_CONFIG_ROUTE {
        out.push_str(&format!("{k}={:?};", v.get(*k).map(ToString::to_string)));
    }
    out.push_str(&format!("providers={:?};", v.get("model_providers").map(ToString::to_string)));
    if let Some(profiles) = v.get("profiles").and_then(toml::Value::as_table) {
        for (name, p) in profiles {
            let provider = p.get("model_provider").map(ToString::to_string);
            out.push_str(&format!("profile.{name}={provider:?};"));
        }
    }
    out
}
