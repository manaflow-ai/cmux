//! Sign-in evidence for the agent CLIs past Claude Code and Codex, from
//! the files and environment each one reads its login from (Leo,
//! 2026-11-05: "i meant can you do all of htem", the accounts row of
//! leo-workspace research/2026-11-05-where-we-stand.md: "Cursor, Grok,
//! OpenCode, Pi: found on PATH or by harness profile; no sign-in check";
//! Muse's check "tests the install, not the sign-in").
//!
//! Presence only, as `claude_auth` does: a variable is set, a login file is
//! there, a JSON file has an entry. No value is kept, logged or answered,
//! nothing runs, and nothing reads the login keychain (cx-hh0vu): a CLI
//! that keeps its login there (Cursor and Copilot on macOS, Gemini with
//! `GEMINI_FORCE_ENCRYPTED_FILE_STORAGE`) and has no file says nothing, so
//! its sign-in stays unknown. A missing file is never signed out either
//! (the module docs of `harness_health`): the CLI may sign in another way.
//! The exceptions are the CLIs whose every sign-in is read here (Copilot,
//! OpenCode's Copilot and OpenRouter, OpenClaw's setup, Muse, DeepSeek, Hermes):
//! with none present they report `SignedOut`, so the picker offers their
//! login instead of an empty or unusable model list.
//!
//! Where each CLI keeps its login:
//! - Gemini CLI: `GEMINI_API_KEY` or `GOOGLE_API_KEY`; else
//!   `<GEMINI_CLI_HOME or ~>/.gemini/oauth_creds.json`, or its encrypted
//!   file store `gemini-credentials.json` (gemini-cli `config/storage.ts`,
//!   `services/keychainService.ts`).
//! - OpenCode: `OPENCODE_AUTH_CONTENT`, else
//!   `<XDG_DATA_HOME or ~/.local/share>/opencode/auth.json`, one entry per
//!   provider (`opencode auth list` reads the same file; `auth/index.ts`).
//!   `github-copilot` and `openrouter` check their own provider entry in that
//!   file (or `OPENCODE_AUTH_CONTENT`, `COPILOT_GITHUB_TOKEN`/`GITHUB_TOKEN`
//!   for Copilot, `OPENROUTER_API_KEY` for OpenRouter) and report `SignedOut`
//!   when none is present.
//! - Pi: `<PI_CODING_AGENT_DIR or ~/.pi/agent>/auth.json`, one entry per
//!   provider (`core/auth-storage.ts`).
//! - Cursor CLI: `CURSOR_API_KEY` or `CURSOR_AUTH_TOKEN`; else
//!   `<XDG_CONFIG_HOME or ~/.config>/cursor/auth.json` (Linux) or
//!   `~/.cursor/auth.json` (where macOS keeps one outside the keychain); else
//!   the account a login names in `<config dir>/cli-config.json` `authInfo`
//!   (email and user id, no token; logout clears it), the config dir being
//!   `CURSOR_CONFIG_DIR`, else `<XDG_CONFIG_HOME>/cursor`, else `~/.cursor`.
//!   On macOS the token itself stays in the keychain, which is not read.
//! - Copilot CLI: `COPILOT_GITHUB_TOKEN`, `GH_TOKEN` or `GITHUB_TOKEN`; else
//!   a signed-in user in `<COPILOT_HOME or ~/.copilot>/config.json`
//!   (`lastLoggedInUser`, `loggedInUsers`; the token itself is in the
//!   keychain or that file), or an entry in
//!   `<XDG_CONFIG_HOME or ~/.config>/github-copilot/{hosts,apps}.json`.
//!   When none is present it reports `SignedOut`.
//! - Grok CLI (xAI's Grok Build): `GROK_API_KEY` or `XAI_API_KEY`; else the
//!   `grok login` session in `<GROK_HOME or ~/.grok>/auth.json` (a SuperGrok
//!   or X Premium+ sign-in; xai-org/grok-build `02-authentication.md`), or
//!   the older CLI's `~/.grok/user-settings.json` `apiKey`.
//! - Antigravity: `GEMINI_API_KEY` (the ACP server takes it); else the ACP
//!   server's own `<GEMINI_HOME or ~/.gemini>/antigravity-acp/acp_token.json`
//!   or the `agy` CLI's .../antigravity-cli/antigravity-oauth-token in that same directory.
//!   Both keep the login in the keychain when one works (macOS "Antigravity
//!   Safe Storage", a Linux secret service) and write the file only without
//!   one, so a keychain sign-in stays unknown; the two logins are separate.
//! - Muse Code: `META_API_KEY`; else a provider in its launcher's login
//!   file, `$MUSE_AUTH_PATH` or `<XDG_CONFIG_HOME or ~/.config>/muse/auth.json`.
//!   Muse keeps its login nowhere else, so with none of them it reports
//!   `SignedOut` (its ACP server refuses every session then).
//! - DeepSeek Harness (`dsh`): `DEEPSEEK_API_KEY`, set or assigned in
//!   `<DSH_HOME or ~/.dsh>/.env`, the Harness-home layer `dsh` loads at boot
//!   (deepseek-ai/deepseek-harness `packages/boot/app-boot` `loadLayeredEnv`,
//!   `packages/util/home-paths` `resolveDshHome`). A project `.env` also
//!   counts there; it depends on the chat's folder, so it is not read here.
//!   With no key there and no `dsh web` sign-in it reports `SignedOut`: its
//!   ACP server still lists its default model then, so only this tells.
//! - Prime Agent: `PRIME_API_KEY` (Prime Inference); else
//!   `<PRIME_AGENT_CODING_AGENT_DIR or ~/.prime/agent>/auth.json`, one entry
//!   per provider; the web-search (`serper`, `eco`) and `mcp:*` entries are
//!   not a model sign-in (prime-agent `pa-types/src/platform/dirs.rs`,
//!   `pa-core/src/auth/types.rs`, `pa-ai/src/env_api_keys.rs`).
//! - Hermes Agent: the provider keys its own setup check counts
//!   (`OPENROUTER_API_KEY`, `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`,
//!   `ANTHROPIC_TOKEN`, `OPENAI_BASE_URL`), set or assigned in
//!   `<HERMES_HOME or ~/.hermes>/.env`; else the active provider's entry in
//!   that home's `auth.json` (hermes-agent `hermes_cli/main.py`
//!   `_has_any_provider_configured`, `hermes_constants.py`). A relative
//!   `HERMES_HOME` gets no answer, as Hermes resolves it from its own folder.

use std::collections::BTreeMap;
use std::io::Read as _;
use std::path::{Path, PathBuf};

use base64::Engine as _;
use serde_json::Value;

use super::Auth;

#[path = "agent_stores.rs"]
mod agent_stores;

/// Fingerprint for a harness's known sign-in files on disk: each candidate path paired with
/// `Some((len, modified_ns))` (or `Some((0, identity_hash))` for refreshing Google/Antigravity
/// JSON OAuth token files) when present, or `None` when absent. Never hashes secret tokens or
/// touches the OS keychain; used to detect sign-ins, account switches, or logouts so cached model
/// lists revalidate immediately without re-probing on routine OAuth access-token refreshes.
pub(crate) type AuthFingerprint = Vec<(PathBuf, Option<(u64, u64)>)>;

/// Known sign-in / credential file paths for harness `family` in `env`.
pub(crate) fn auth_file_paths(family: &str, env: &BTreeMap<String, String>) -> Vec<PathBuf> {
    let Some(home) =
        env.get("HOME").filter(|h| !h.is_empty()).map(PathBuf::from).or_else(dirs::home_dir)
    else {
        return Vec::new();
    };
    let dir = |key: &str, fallback: PathBuf| {
        env.get(key).filter(|v| !v.is_empty()).map(PathBuf::from).unwrap_or(fallback)
    };
    match family {
        "antigravity" => {
            let folder = dir("GEMINI_HOME", home.join(".gemini"));
            vec![
                folder.join("antigravity-acp/acp_token.json"),
                folder.join("antigravity-cli/antigravity-oauth-token"),
            ]
        }
        "gemini" => {
            let folder = dir("GEMINI_CLI_HOME", home).join(".gemini");
            vec![
                folder.join("oauth_creds.json"),
                folder.join("gemini-credentials.json"),
                folder.join("google_accounts.json"),
            ]
        }
        "opencode" | "opencode-v2" | "github-copilot" | "openrouter" => {
            vec![opencode_auth_file(env, &home)]
        }
        "pi" => {
            let folder = dir("PI_CODING_AGENT_DIR", home.join(".pi/agent"));
            vec![folder.join("auth.json"), folder.join("models.json")]
        }
        // oh-my-pi keeps its provider logins in `agent.db` (table `auth_credentials`), which `omp
        // login` writes and checkpoints as it exits (omp 19.6.0).
        "omp" => {
            let folder = dir("PI_CODING_AGENT_DIR", home.join(".omp/agent"));
            vec![folder.join("agent.db"), folder.join("agent.db-wal"), folder.join("models.json")]
        }
        "kiro" => agent_stores::kiro_watch_paths(env, &home),
        "cursor" => vec![
            dir("XDG_CONFIG_HOME", home.join(".config")).join("cursor/auth.json"),
            home.join(".cursor/auth.json"),
            cursor_config_dir(env, &home).join(CURSOR_CLI_CONFIG),
        ],
        "copilot" | "github-copilot-cli" => {
            let xdg_config = dir("XDG_CONFIG_HOME", home.join(".config"));
            vec![
                dir("COPILOT_HOME", home.join(".copilot")).join("config.json"),
                xdg_config.join("github-copilot/hosts.json"),
                xdg_config.join("github-copilot/apps.json"),
            ]
        }
        "grok" => vec![
            dir("GROK_HOME", home.join(".grok")).join("auth.json"),
            home.join(".grok/user-settings.json"),
        ],
        "deepseek" => {
            let dsh = dir("DSH_HOME", home.join(".dsh"));
            vec![dsh.join(".env"), dsh.join(".credentials.yaml")]
        }
        "prime" => {
            vec![dir("PRIME_AGENT_CODING_AGENT_DIR", home.join(".prime/agent")).join("auth.json")]
        }
        "hermes" => {
            let suffix = env.get("HERMES_DATA_DIR_SUFFIX").map(String::as_str).unwrap_or("");
            let folder = match env.get("HERMES_HOME").map(|v| v.trim()).filter(|v| !v.is_empty()) {
                Some(named) => {
                    let p = PathBuf::from(named);
                    if !p.is_absolute() {
                        return Vec::new();
                    }
                    p
                }
                None => home.join(format!(".hermes{suffix}")),
            };
            vec![folder.join(".env"), folder.join("auth.json")]
        }
        "muse" | "muse-code" => vec![muse_auth_file(env, &home)],
        "openclaw" => vec![openclaw_config(env, &home)],
        "claude" => vec![dir("CLAUDE_CONFIG_DIR", home.join(".claude")).join(".credentials.json")],
        "codex" => vec![dir("CODEX_HOME", home.join(".codex")).join("auth.json")],
        _ => Vec::new(),
    }
}

/// Sentinel `len` component in [`AuthFingerprint`] for a JSON OAuth token file fingerprinted by
/// its non-secret account identity (`auth_method` + account email/subject) rather than raw file
/// metadata. Zero never collides with `(meta.len(), modified_ns)` for a non-empty token file.
const OAUTH_IDENTITY_TAG: u64 = 0;

/// Maximum JSON OAuth token file size read when extracting non-secret account identity.
const MAX_OAUTH_TOKEN_BYTES: u64 = 64 * 1024;

/// Non-secret account identifier from a JSON OAuth token file: `email` or `id_token_email`,
/// else the unverified `email` or `sub` claim of `id_token` / `/token/id_token`.
/// Never reads, returns, or hashes secret token values.
fn oauth_token_identity(v: &Value) -> Option<String> {
    let pick_email = |val: Option<&Value>| {
        val.and_then(Value::as_str).map(str::trim).filter(|s| s.contains('@')).map(str::to_owned)
    };
    if let Some(email) = pick_email(v.get("email")).or_else(|| pick_email(v.get("id_token_email")))
    {
        return Some(email);
    }
    let jwt = v
        .get("id_token")
        .and_then(Value::as_str)
        .or_else(|| v.pointer("/token/id_token").and_then(Value::as_str))?;
    let payload = jwt.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload.trim_end_matches('='))
        .ok()?;
    let claims = serde_json::from_slice::<Value>(&bytes).ok()?;
    if let Some(email) = pick_email(claims.get("email")) {
        return Some(email);
    }
    claims
        .get("sub")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| format!("sub:{s}"))
}

/// Stable account-identity stamp for JSON OAuth token files whose access tokens refresh on disk
/// while sessions run (`antigravity-oauth-token`, `acp_token.json`, `oauth_creds.json`).
/// Returns `None` for non-JSON, oversized, or identity-less files (including brief non-atomic
/// partial writes) so callers fall back to `(meta.len(), modified_ns)`.
fn oauth_account_stamp(path: &Path, len: u64) -> Option<(u64, u64)> {
    if len == 0 || len > MAX_OAUTH_TOKEN_BYTES {
        return None;
    }
    let file = std::fs::File::open(path).ok()?;
    let mut raw = zeroize::Zeroizing::new(Vec::with_capacity(usize::try_from(len).unwrap_or(0)));
    file.take(MAX_OAUTH_TOKEN_BYTES + 1).read_to_end(&mut raw).ok()?;
    if raw.len() as u64 > MAX_OAUTH_TOKEN_BYTES {
        return None;
    }
    let v: Value = serde_json::from_slice(&raw).ok()?;
    let obj = v.as_object()?;
    let account = oauth_token_identity(&v)?;
    let auth_method = obj.get("auth_method").and_then(Value::as_str).map(str::trim).unwrap_or("");
    Some((OAUTH_IDENTITY_TAG, identity_hash(&[auth_method.as_bytes(), &[0u8], account.as_bytes()])))
}

/// FNV-1a over `parts`: a stable stamp for a non-secret account identity.
fn identity_hash(parts: &[&[u8]]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for part in parts {
        for &b in *part {
            hash ^= u64::from(b);
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
    }
    hash
}

/// Cursor CLI's settings file, which also names the signed-in account (`authInfo`).
const CURSOR_CLI_CONFIG: &str = "cli-config.json";

/// Cursor CLI's config folder, by its own rule: `CURSOR_CONFIG_DIR`, else
/// `<XDG_CONFIG_HOME>/cursor`, else `~/.cursor`.
fn cursor_config_dir(env: &BTreeMap<String, String>, home: &Path) -> PathBuf {
    let named = |key: &str| env.get(key).map(|v| v.trim()).filter(|v| !v.is_empty());
    match (named("CURSOR_CONFIG_DIR"), named("XDG_CONFIG_HOME")) {
        (Some(dir), _) => PathBuf::from(dir),
        (None, Some(xdg)) => PathBuf::from(xdg).join("cursor"),
        (None, None) => home.join(".cursor"),
    }
}

/// The account a Cursor login names in `cli-config.json` (`authInfo` email, else user or auth
/// id; never a token). None while signed out: logout clears `authInfo`.
fn cursor_account(config: &Value) -> Option<String> {
    let info = config.get("authInfo")?;
    ["email", "userId", "authId"].iter().find_map(|key| match info.get(*key)? {
        Value::String(s) if !s.trim().is_empty() => Some(s.trim().to_owned()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    })
}

fn is_refreshing_oauth_token_file(family: &str, path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    match family {
        "antigravity" => matches!(name, "antigravity-oauth-token" | "acp_token.json"),
        "gemini" => name == "oauth_creds.json",
        _ => false,
    }
}

/// Fingerprint of `auth_file_paths(family, env)` (no OS keychain access, never hashes secrets).
/// For Google/Antigravity JSON OAuth token files, fingerprints non-secret account identity
/// (`auth_method` + email/sub) so routine access-token refreshes do not re-probe or drain spares.
/// Returns `None` when `family` has no known auth file paths.
pub(crate) fn auth_fingerprint(
    family: &str,
    env: &BTreeMap<String, String>,
) -> Option<AuthFingerprint> {
    let mut paths = auth_file_paths(family, env);
    if family == "antigravity"
        && let Some(scoped) = env.get("GEMINI_HOME").filter(|v| !v.is_empty())
    {
        let store = Path::new(scoped);
        if crate::agent_login::antigravity_keychain::present(store) {
            paths.push(
                crate::agent_login::antigravity_home::private_home_of(store)
                    .join("Library/Keychains/login.keychain-db"),
            );
        }
    }
    if paths.is_empty() {
        return None;
    }
    let mut stamps: AuthFingerprint = paths
        .into_iter()
        .map(|path| {
            let stamp = std::fs::metadata(&path).ok().and_then(|meta| {
                if meta.is_file()
                    && is_refreshing_oauth_token_file(family, &path)
                    && let Some(identity) = oauth_account_stamp(&path, meta.len())
                {
                    return Some(identity);
                }
                // Cursor's settings share the file with its account: only the account counts.
                if meta.is_file()
                    && family == "cursor"
                    && path.file_name().is_some_and(|n| n == CURSOR_CLI_CONFIG)
                    && let Some(config) = read_json(&path)
                {
                    let account = cursor_account(&config).unwrap_or_default();
                    return Some((OAUTH_IDENTITY_TAG, identity_hash(&[account.as_bytes()])));
                }
                let since = meta.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?;
                let modified_ns = u64::try_from(since.as_nanos()).ok()?;
                Some((meta.len(), modified_ns))
            });
            (path, stamp)
        })
        .collect();
    // Presence-only env stamps (never hashes secret values) so setting or clearing an auth
    // env variable also triggers a re-probe.
    let push_env = |stamps: &mut AuthFingerprint, key: &str, present: bool| {
        stamps.push((PathBuf::from(format!("env:{key}")), present.then_some((1, 0))));
    };
    let var = |key: &str| env.get(key).is_some_and(|v| !v.trim().is_empty());
    match family {
        "github-copilot" => {
            for key in ["COPILOT_GITHUB_TOKEN", "GITHUB_TOKEN"] {
                push_env(&mut stamps, key, var(key));
            }
            push_env(
                &mut stamps,
                "OPENCODE_AUTH_CONTENT",
                opencode_inline_has_provider(env, &["github-copilot", "github-copilot-enterprise"]),
            );
        }
        "openrouter" => {
            push_env(&mut stamps, "OPENROUTER_API_KEY", var("OPENROUTER_API_KEY"));
            push_env(
                &mut stamps,
                "OPENCODE_AUTH_CONTENT",
                opencode_inline_has_provider(env, &["openrouter"]),
            );
        }
        "copilot" | "github-copilot-cli" => {
            for key in ["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"] {
                push_env(&mut stamps, key, var(key));
            }
        }
        "muse" | "muse-code" => {
            push_env(&mut stamps, "META_API_KEY", var("META_API_KEY"));
        }
        "omp" => {
            push_env(&mut stamps, "OMP_AUTH_BROKER", var("OMP_AUTH_BROKER"));
            push_env(
                &mut stamps,
                "MULTI_PROVIDER_ENV",
                agent_stores::any_env_set(env, agent_stores::MULTI_PROVIDER_ENV_KEYS).is_some(),
            );
        }
        "kiro" => {
            push_env(&mut stamps, "KIRO_API_KEY", var("KIRO_API_KEY"));
        }
        "pi" => {
            push_env(
                &mut stamps,
                "MULTI_PROVIDER_ENV",
                agent_stores::any_env_set(env, agent_stores::MULTI_PROVIDER_ENV_KEYS).is_some(),
            );
        }
        "grok" => {
            for key in ["GROK_API_KEY", "XAI_API_KEY", "GROK_BUILD_API_KEY"] {
                push_env(&mut stamps, key, var(key));
            }
        }
        "prime" => {
            push_env(&mut stamps, "PRIME_API_KEY", var("PRIME_API_KEY"));
        }
        "hermes" => {
            for key in [
                "OPENROUTER_API_KEY",
                "OPENAI_API_KEY",
                "ANTHROPIC_API_KEY",
                "ANTHROPIC_TOKEN",
                "OPENAI_BASE_URL",
            ] {
                push_env(&mut stamps, key, var(key));
            }
        }
        _ => {}
    }
    Some(stamps)
}

/// Whether `program` is harness `family`'s own agent (or its ACP adapter), by its exact program
/// name, whose login files `file_auth` reads: a wrapper (`my-gemini-wrapper`, `ssh`) may run it
/// elsewhere.
pub(crate) fn own_program(family: &str, program: &str) -> bool {
    // Only for the agent itself (or its ACP adapter), by its exact program
    // name: a wrapper (`my-gemini-wrapper`, `ssh`) may run it elsewhere.
    let names: &[&str] = match family {
        "gemini" => &["gemini"],
        "opencode" | "opencode-v2" | "github-copilot" | "openrouter" => &["opencode", "opencode2"],
        "pi" => &["pi", "pi-acp"],
        "omp" => &["omp"],
        "kiro" => &["kiro-cli"],
        "cursor" => &["cursor-agent", "agent"],
        "copilot" | "github-copilot-cli" => &["copilot"],
        "grok" => &["grok"],
        "muse" | "muse-code" => &["muse", "muse-acp"],
        "antigravity" => &["agy", "agy_acp_server.par"],
        "deepseek" => &["dsh"],
        "prime" => &["prime-agent"],
        "hermes" => &["hermes"],
        "openclaw" => &["openclaw"],
        _ => return false,
    };
    // Windows names them `gemini.exe`, `opencode.cmd` (an npm shim).
    let program = [".exe", ".cmd", ".bat"]
        .iter()
        .find_map(|suffix| program.strip_suffix(suffix))
        .unwrap_or(program);
    names.contains(&program)
}

/// The sign-in evidence for harness `family` whose program is `program`, in
/// the environment `env` it starts with. None: no evidence either way.
pub(crate) fn file_auth(
    family: &str,
    program: &str,
    env: &BTreeMap<String, String>,
) -> Option<(Auth, Option<String>)> {
    if !own_program(family, program) {
        return None;
    }
    let var = |key: &str| env.get(key).is_some_and(|v| !v.trim().is_empty());
    let set =
        |keys: &[&str]| keys.iter().find(|k| var(k)).map(|k| signed_in(format!("{k} is set")));
    let home =
        env.get("HOME").filter(|h| !h.is_empty()).map(PathBuf::from).or_else(dirs::home_dir)?;
    let dir = |key: &str, fallback: PathBuf| {
        env.get(key).filter(|v| !v.is_empty()).map(PathBuf::from).unwrap_or(fallback)
    };
    match family {
        "gemini" => set(&["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS"])
            .or_else(|| {
                let folder = dir("GEMINI_CLI_HOME", home.clone()).join(".gemini");
                ["oauth_creds.json", "gemini-credentials.json"]
                    .iter()
                    .map(|name| folder.join(name))
                    .find(|file| non_empty(file))
                    .map(holds)
                    .or_else(|| {
                        let accounts = folder.join("google_accounts.json");
                        let json = read_json(&accounts)?;
                        match json.get("active").and_then(Value::as_str).map(str::trim) {
                            Some(active) if !active.is_empty() => Some(signed_in(format!(
                                "{} names an active Google account",
                                accounts.display()
                            ))),
                            _ => Some((
                                Auth::SignedOut,
                                Some(format!("no active Google account in {}", accounts.display())),
                            )),
                        }
                    })
            }),
        "opencode" | "opencode-v2" => set(&["OPENCODE_AUTH_CONTENT"]).or_else(|| {
            let file = opencode_auth_file(env, &home);
            providers(&file)
        }),
        "github-copilot" => {
            const IDS: &[&str] = &["github-copilot", "github-copilot-enterprise"];
            set(&["COPILOT_GITHUB_TOKEN", "GITHUB_TOKEN"])
                .or_else(|| {
                    opencode_inline_has_provider(env, IDS)
                        .then(|| signed_in("OPENCODE_AUTH_CONTENT signs in github-copilot".into()))
                })
                .or_else(|| {
                    let file = opencode_auth_file(env, &home);
                    if has_provider(&file, IDS) {
                        Some(signed_in(format!("{} signs in github-copilot", file.display())))
                    } else {
                        Some((
                            Auth::SignedOut,
                            Some(format!("no github-copilot sign-in in {}", file.display())),
                        ))
                    }
                })
        }
        "openrouter" => set(&["OPENROUTER_API_KEY"])
            .or_else(|| {
                opencode_inline_has_provider(env, &["openrouter"])
                    .then(|| signed_in("OPENCODE_AUTH_CONTENT signs in openrouter".into()))
            })
            .or_else(|| {
                let file = opencode_auth_file(env, &home);
                if has_provider(&file, &["openrouter"]) {
                    Some(signed_in(format!("{} signs in openrouter", file.display())))
                } else {
                    Some((
                        Auth::SignedOut,
                        Some(format!(
                            "no openrouter sign-in in {} and OPENROUTER_API_KEY is not set",
                            file.display()
                        )),
                    ))
                }
            }),
        "omp" => agent_stores::omp_auth(env, &home, read_json),
        "kiro" => agent_stores::kiro_auth(env, &home),
        "pi" => agent_stores::any_env_set(env, agent_stores::MULTI_PROVIDER_ENV_KEYS)
            .map(|key| signed_in(format!("{key} is set")))
            .or_else(|| {
                let folder = dir("PI_CODING_AGENT_DIR", home.join(".pi/agent"));
                let auth = folder.join("auth.json");
                let models = folder.join("models.json");
                providers(&auth)
                    .or_else(|| {
                        agent_stores::has_custom_models(&models, read_json).then(|| {
                            signed_in(format!("{} configures a model provider", models.display()))
                        })
                    })
                    .or_else(|| {
                        Some((
                            Auth::SignedOut,
                            Some(format!("no Pi sign-in in {}", auth.display())),
                        ))
                    })
            }),
        "cursor" => set(&["CURSOR_API_KEY", "CURSOR_AUTH_TOKEN"]).or_else(|| {
            [
                dir("XDG_CONFIG_HOME", home.join(".config")).join("cursor/auth.json"),
                home.join(".cursor/auth.json"),
            ]
            .into_iter()
            .find(|file| non_empty(file))
            .map(holds)
            .or_else(|| {
                let file = cursor_config_dir(env, &home).join(CURSOR_CLI_CONFIG);
                cursor_account(&read_json(&file)?)
                    .map(|_| signed_in(format!("{} names a signed-in account", file.display())))
            })
        }),
        "copilot" | "github-copilot-cli" => {
            set(&["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"])
                .or_else(|| {
                    let file = dir("COPILOT_HOME", home.join(".copilot")).join("config.json");
                    copilot_has_user(&file)
                        .then(|| signed_in(format!("{} names a signed-in user", file.display())))
                })
                .or_else(|| {
                    let xdg = dir("XDG_CONFIG_HOME", home.join(".config"));
                    [xdg.join("github-copilot/hosts.json"), xdg.join("github-copilot/apps.json")]
                        .into_iter()
                        .find_map(|file| providers(&file))
                })
                .or_else(|| {
                    let file = dir("COPILOT_HOME", home.join(".copilot")).join("config.json");
                    Some((
                        Auth::SignedOut,
                        Some(format!("no Copilot sign-in in {}", file.display())),
                    ))
                })
        }
        "grok" => set(&["GROK_API_KEY", "XAI_API_KEY", "GROK_BUILD_API_KEY"])
            .or_else(|| {
                let session = dir("GROK_HOME", home.join(".grok")).join("auth.json");
                if non_empty(&session) {
                    return Some(holds(session));
                }
                let file = home.join(".grok/user-settings.json");
                let key = read_json(&file)?
                    .get("apiKey")
                    .and_then(Value::as_str)
                    .is_some_and(|k| !k.trim().is_empty());
                key.then(|| signed_in(format!("{} holds an API key", file.display())))
            })
            .or_else(|| {
                let session = dir("GROK_HOME", home.join(".grok")).join("auth.json");
                Some((
                    Auth::SignedOut,
                    Some(format!(
                        "no Grok sign-in in {} and no API key env var is set",
                        session.display()
                    )),
                ))
            }),
        "antigravity" => set(&["GEMINI_API_KEY"]).or_else(|| {
            let gemini_dir = dir("GEMINI_HOME", home.join(".gemini"));
            [
                gemini_dir.join("antigravity-acp/acp_token.json"),
                gemini_dir.join("antigravity-cli/antigravity-oauth-token"),
            ]
            .into_iter()
            .find(|file| non_empty(file))
            .map(holds)
            .or_else(|| {
                let scoped = env.get("GEMINI_HOME").is_some_and(|v| !v.is_empty());
                (scoped && crate::agent_login::antigravity_keychain::present(&gemini_dir)).then(
                    || {
                        (
                            Auth::SignedIn,
                            Some(format!(
                                "Antigravity account signed in via private keychain for {}",
                                gemini_dir.display()
                            )),
                        )
                    },
                )
            })
        }),
        // Signed out when none of its sign-ins is there: `dsh --profile acp` with no key still
        // lists `deepseek-v4-flash` (dsh 0.3.0-rc.2, scratch HOME 2026-12-14), so the picker
        // showed a model no prompt could use; other providers' keys add nothing to its list.
        "deepseek" => set(&["DEEPSEEK_API_KEY"]).or_else(|| {
            let dsh = dir("DSH_HOME", home.join(".dsh"));
            dotenv_sets(&dsh.join(".env"), &["DEEPSEEK_API_KEY"])
                .or_else(|| dsh_credentials_signed_in(&dsh.join(".credentials.yaml")))
                .or_else(|| {
                    Some((
                        Auth::SignedOut,
                        Some(format!(
                            "DEEPSEEK_API_KEY is not set and {} holds no DeepSeek sign-in",
                            dsh.display()
                        )),
                    ))
                })
        }),
        // No `SignedOut` here: another provider's key in its environment (`OPENAI_API_KEY`,
        // `ANTHROPIC_API_KEY`, `OPENROUTER_API_KEY`...) lists that provider's models (prime-agent
        // 0.4, scratch HOME 2026-12-14). Its probe answer decides (`no_provider_refusal`).
        "prime" => set(&["PRIME_API_KEY"]).or_else(|| {
            let file =
                dir("PRIME_AGENT_CODING_AGENT_DIR", home.join(".prime/agent")).join("auth.json");
            // Web search and MCP servers keep their keys in the same file.
            providers_where(&file, |id| !matches!(id, "serper" | "eco") && !id.starts_with("mcp:"))
        }),
        "hermes" => {
            const KEYS: &[&str] = &[
                "OPENROUTER_API_KEY",
                "OPENAI_API_KEY",
                "ANTHROPIC_API_KEY",
                "ANTHROPIC_TOKEN",
                "OPENAI_BASE_URL",
            ];
            let suffix = env.get("HERMES_DATA_DIR_SUFFIX").map(String::as_str).unwrap_or("");
            let folder = match env.get("HERMES_HOME").map(|v| v.trim()).filter(|v| !v.is_empty()) {
                Some(named) => Some(PathBuf::from(named)).filter(|p| p.is_absolute())?,
                None => home.join(format!(".hermes{suffix}")),
            };
            set(KEYS)
                .or_else(|| dotenv_sets(&folder.join(".env"), KEYS))
                .or_else(|| {
                    let file = folder.join("auth.json");
                    let store = read_json(&file)?;
                    let active = store.get("active_provider").and_then(Value::as_str)?.trim();
                    let entry = store.get("providers")?.get(active).is_some_and(Value::is_object);
                    (!active.is_empty() && entry).then(|| {
                        signed_in(format!("{} signs in its active provider", file.display()))
                    })
                })
                .or_else(|| {
                    Some((
                        Auth::SignedOut,
                        Some(format!("no Hermes sign-in in {}", folder.display())),
                    ))
                })
        }
        // OpenClaw's ACP command only bridges to its local Gateway, which `openclaw onboard` sets
        // up and writes `openclaw.json` for. A fresh install has no such file and its `openclaw
        // acp` exits at once (the refusal goes only to its log): setup owed, not a broken install.
        // With the file present, the probe decides.
        "openclaw" => {
            let file = openclaw_config(env, &home);
            (!file.exists()).then(|| {
                (
                    Auth::SignedOut,
                    Some(format!(
                        "OpenClaw is not set up yet: no {}; `openclaw onboard` sets it up",
                        file.display()
                    )),
                )
            })
        }
        "muse" | "muse-code" => set(&["META_API_KEY"]).or_else(|| {
            let file = muse_auth_file(env, &home);
            if muse_providers(&file) == Some(true) {
                return Some(signed_in(format!("{} signs in a provider", file.display())));
            }
            // Signed out only when neither file the launcher and the CLI read signs in: Muse
            // 1.4.28 refuses every session then ("log in to Muse before opening a session",
            // scratch HOME 2026-12-14), and nothing else (no keychain) holds its login.
            let default = muse_default_auth_file(env, &home);
            let signed_out = muse_providers(&file) == Some(false)
                && (default == file || muse_providers(&default) == Some(false));
            signed_out
                .then(|| (Auth::SignedOut, Some(format!("no Muse sign-in in {}", file.display()))))
        }),
        _ => None,
    }
}

/// OpenCode's auth file: `<XDG_DATA_HOME or ~/.local/share>/opencode/auth.json`.
fn opencode_auth_file(env: &BTreeMap<String, String>, home: &Path) -> PathBuf {
    env.get("XDG_DATA_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".local/share"))
        .join("opencode/auth.json")
}

/// Whether `OPENCODE_AUTH_CONTENT` is a JSON object with an object entry for any id in `ids`.
fn opencode_inline_has_provider(env: &BTreeMap<String, String>, ids: &[&str]) -> bool {
    let Some(raw) = env.get("OPENCODE_AUTH_CONTENT").map(String::as_str) else {
        return false;
    };
    if raw.len() as u64 > JSON_CAP {
        return false;
    }
    serde_json::from_str::<Value>(raw)
        .ok()
        .and_then(|v| {
            v.as_object().map(|obj| ids.iter().any(|id| obj.get(*id).is_some_and(Value::is_object)))
        })
        .unwrap_or(false)
}

/// Whether JSON file `file` has an object entry for any provider id in `ids`.
fn has_provider(file: &Path, ids: &[&str]) -> bool {
    read_json(file)
        .and_then(|v| {
            v.as_object().map(|obj| ids.iter().any(|id| obj.get(*id).is_some_and(Value::is_object)))
        })
        .unwrap_or(false)
}

/// Muse's login file: `$MUSE_AUTH_PATH`, else `<XDG_CONFIG_HOME or ~/.config>/muse/auth.json`
/// (the `muse` launcher script, Muse 1.4.28), its providers under `providers`.
fn muse_auth_file(env: &BTreeMap<String, String>, home: &Path) -> PathBuf {
    let named = |key: &str| env.get(key).filter(|v| !v.trim().is_empty()).map(PathBuf::from);
    named("MUSE_AUTH_PATH").unwrap_or_else(|| muse_default_auth_file(env, home))
}

/// The login file Muse's CLI itself reads, whatever `$MUSE_AUTH_PATH` names (that variable is the
/// launcher's: Muse 1.4.28 with it naming a missing file still listed its models, 2026-12-14).
fn muse_default_auth_file(env: &BTreeMap<String, String>, home: &Path) -> PathBuf {
    env.get("XDG_CONFIG_HOME")
        .filter(|v| !v.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".config"))
        .join("muse/auth.json")
}

/// Whether Muse login file `file` signs in a provider: `Some(false)` when it is missing or names
/// none, `None` when it is there but cannot be read (no answer either way).
fn muse_providers(file: &Path) -> Option<bool> {
    if !file.exists() {
        return Some(false);
    }
    let store = read_json(file)?;
    Some(
        store
            .get("providers")
            .and_then(Value::as_object)
            .is_some_and(|p| p.values().any(Value::is_object)),
    )
}

/// The `openclaw.json` `openclaw onboard` writes: `$OPENCLAW_CONFIG_PATH`, else
/// `<OPENCLAW_STATE_DIR or ~/.openclaw>/openclaw.json`.
fn openclaw_config(env: &BTreeMap<String, String>, home: &Path) -> PathBuf {
    let named = |key: &str| env.get(key).filter(|v| !v.trim().is_empty()).map(PathBuf::from);
    named("OPENCLAW_CONFIG_PATH").unwrap_or_else(|| {
        named("OPENCLAW_STATE_DIR").unwrap_or_else(|| home.join(".openclaw")).join("openclaw.json")
    })
}

/// A `.env` file that assigns one of `keys` a value (`KEY=v`, `export KEY="v"`;
/// `#` lines skipped), as `dsh` and Hermes read theirs. Only the name is kept.
fn dotenv_sets(file: &Path, keys: &[&str]) -> Option<(Auth, Option<String>)> {
    let meta = std::fs::metadata(file).ok()?;
    if !meta.is_file() || meta.len() > JSON_CAP {
        return None;
    }
    let text = std::fs::read_to_string(file).ok()?;
    let key = text.lines().find_map(|line| {
        let line = line.trim();
        let line = line.strip_prefix("export ").unwrap_or(line);
        let (key, value) = line.split_once('=').filter(|_| !line.starts_with('#'))?;
        let value = value.trim().trim_matches(|c| c == '\'' || c == '"');
        keys.iter().find(|k| **k == key.trim() && !value.is_empty())
    })?;
    Some(signed_in(format!("{} sets {key}", file.display())))
}

pub(crate) fn copilot_has_user(file: &Path) -> bool {
    let Some(config) = read_json(file) else { return false };
    let named = |user: &Value| {
        user.get("login").and_then(Value::as_str).is_some_and(|s| !s.trim().is_empty())
    };
    config.get("lastLoggedInUser").is_some_and(named)
        || config
            .get("loggedInUsers")
            .and_then(Value::as_array)
            .is_some_and(|users| users.iter().any(named))
}

fn signed_in(detail: String) -> (Auth, Option<String>) {
    (Auth::SignedIn, Some(detail))
}

fn holds(file: PathBuf) -> (Auth, Option<String>) {
    signed_in(format!("{} holds a sign-in", file.display()))
}

fn non_empty(file: &Path) -> bool {
    std::fs::metadata(file).is_ok_and(|m| m.is_file() && m.len() > 2)
}

/// The most of a login file read: these are a few hundred bytes.
const JSON_CAP: u64 = 256 * 1024;

fn read_json(file: &Path) -> Option<Value> {
    let meta = std::fs::metadata(file).ok()?;
    if !meta.is_file() || meta.len() > JSON_CAP {
        return None;
    }
    // Copilot's config is JSONC; its comments are whole lines.
    let text = std::fs::read_to_string(file).ok()?;
    let body: String = text
        .lines()
        .filter(|line| !line.trim_start().starts_with("//"))
        .collect::<Vec<_>>()
        .join("\n");
    serde_json::from_str(&body).ok()
}

/// A login file keyed by provider id (OpenCode, Pi): signed in with at
/// least one provider entry. Only the keys are counted.
fn providers(file: &Path) -> Option<(Auth, Option<String>)> {
    providers_where(file, |_| true)
}

/// `providers`, counting only the entries whose id `counts`.
fn providers_where(file: &Path, counts: impl Fn(&str) -> bool) -> Option<(Auth, Option<String>)> {
    let count =
        read_json(file)?.as_object()?.iter().filter(|(id, v)| v.is_object() && counts(id)).count();
    (count > 0).then(|| {
        let what = if count == 1 { "1 provider".to_owned() } else { format!("{count} providers") };
        signed_in(format!("{} signs in {what}", file.display()))
    })
}

/// `dsh web` saves its browser account sign-in in `$DSH_HOME/.credentials.yaml` under
/// `records:` as `deepseek-account-platform/<profile>:` with a non-empty `token:` field;
/// `deepseek-account-platform/device:` holds only a device id written before sign-in.
fn dsh_credentials_signed_in(file: &Path) -> Option<(Auth, Option<String>)> {
    let meta = std::fs::metadata(file).ok()?;
    if !meta.is_file() || meta.len() > JSON_CAP {
        return None;
    }
    let text = std::fs::read_to_string(file).ok()?;
    let mut in_account_record = false;
    let mut record_indent = 0usize;
    for raw in text.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();
        if in_account_record && indent <= record_indent {
            in_account_record = false;
        }
        if !in_account_record {
            if let Some(key) = trimmed.strip_suffix(':') {
                let key = key.trim_matches(|c| c == '"' || c == '\'');
                if key.starts_with("deepseek-account-platform/")
                    && key != "deepseek-account-platform/device"
                {
                    in_account_record = true;
                    record_indent = indent;
                }
            }
        } else if let Some(rest) = trimmed.strip_prefix("token:") {
            let value = rest.trim().trim_matches(|c| c == '"' || c == '\'');
            if !value.is_empty() && value != "null" && value != "~" {
                return Some(signed_in(format!(
                    "{} holds a DeepSeek account sign-in",
                    file.display()
                )));
            }
        }
    }
    None
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "agent_files_tests.rs"]
mod tests;
