//! Read-only credential store checks for SQLite- and multi-provider-backed agent CLIs
//! (`omp`, `kiro`, `pi`, `prime`). Presence only: never reads or returns secret values,
//! never creates or mutates files, and never queries the OS keychain.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use cmux_chat_index::{SqlitePresence, sqlite_has_any_row};
use serde_json::Value;

use super::super::Auth;

/// Standard model-provider API key environment variables recognized by multi-provider
/// agent CLIs (`omp`, `pi`, `prime`). Presence only: values are never read or logged.
pub(super) const MULTI_PROVIDER_ENV_KEYS: &[&str] = &[
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_OAUTH_TOKEN",
    "OPENAI_API_KEY",
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "OPENROUTER_API_KEY",
    "XAI_API_KEY",
    "GROQ_API_KEY",
    "CEREBRAS_API_KEY",
    "MISTRAL_API_KEY",
    "DEEPSEEK_API_KEY",
    "HF_TOKEN",
    "ZAI_API_KEY",
    "MINIMAX_API_KEY",
    "KIMI_API_KEY",
    "MOONSHOT_API_KEY",
    "TOGETHER_API_KEY",
    "FIREWORKS_API_KEY",
    "PERPLEXITY_API_KEY",
    "GITHUB_TOKEN",
    "COPILOT_GITHUB_TOKEN",
    "AZURE_OPENAI_API_KEY",
    "AWS_ACCESS_KEY_ID",
    "AWS_PROFILE",
    "AWS_BEARER_TOKEN_BEDROCK",
    "GOOGLE_CLOUD_PROJECT",
    "GOOGLE_APPLICATION_CREDENTIALS",
    "OPENAI_BASE_URL",
    "ANTHROPIC_BASE_URL",
];

fn var_set(env: &BTreeMap<String, String>, key: &str) -> bool {
    env.get(key).is_some_and(|v| !v.trim().is_empty())
}

pub(super) fn any_env_set(
    env: &BTreeMap<String, String>,
    keys: &[&'static str],
) -> Option<&'static str> {
    keys.iter().copied().find(|k| var_set(env, k))
}

fn dir(env: &BTreeMap<String, String>, key: &str, fallback: PathBuf) -> PathBuf {
    env.get(key).filter(|v| !v.is_empty()).map(PathBuf::from).unwrap_or(fallback)
}

/// Candidate `data.sqlite3` paths for `kiro-cli`: macOS `~/Library/Application Support/kiro-cli`
/// and XDG `<XDG_DATA_HOME or ~/.local/share>/kiro-cli`, native platform first.
pub(super) fn kiro_db_paths(env: &BTreeMap<String, String>, home: &Path) -> Vec<PathBuf> {
    let mac = home.join("Library/Application Support/kiro-cli/data.sqlite3");
    let xdg = dir(env, "XDG_DATA_HOME", home.join(".local/share")).join("kiro-cli/data.sqlite3");
    let mut out = if cfg!(target_os = "macos") { vec![mac, xdg] } else { vec![xdg, mac] };
    out.dedup();
    out
}

/// Watched files for `kiro` (`data.sqlite3` and its WAL sidecar).
pub(super) fn kiro_watch_paths(env: &BTreeMap<String, String>, home: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for db in kiro_db_paths(env, home) {
        let mut wal = db.as_os_str().to_owned();
        wal.push("-wal");
        out.push(db);
        out.push(PathBuf::from(wal));
    }
    out
}

/// oh-my-pi (`omp`) CLI auth state: `OMP_AUTH_BROKER` or provider API key env vars, else
/// custom `models.json` providers, else active rows in `<PI_CODING_AGENT_DIR or ~/.omp/agent>/agent.db`
/// (`auth_credentials WHERE disabled_cause IS NULL` or `auth_broker_local_providers`).
pub(super) fn omp_auth(
    env: &BTreeMap<String, String>,
    home: &Path,
    read_json: fn(&Path) -> Option<Value>,
) -> Option<(Auth, Option<String>)> {
    if var_set(env, "OMP_AUTH_BROKER") {
        return Some((Auth::SignedIn, Some("OMP_AUTH_BROKER is set".into())));
    }
    if let Some(key) = any_env_set(env, MULTI_PROVIDER_ENV_KEYS) {
        return Some((Auth::SignedIn, Some(format!("{key} is set"))));
    }
    let folder = dir(env, "PI_CODING_AGENT_DIR", home.join(".omp/agent"));
    let models = folder.join("models.json");
    if has_custom_models(&models, read_json) {
        return Some((
            Auth::SignedIn,
            Some(format!("{} configures a model provider", models.display())),
        ));
    }
    let db = folder.join("agent.db");
    if !db.is_file() {
        return Some((Auth::SignedOut, Some(format!("no oh-my-pi sign-in in {}", db.display()))));
    }
    match sqlite_has_any_row(
        &db,
        &[
            "SELECT 1 FROM auth_credentials WHERE disabled_cause IS NULL LIMIT 1",
            "SELECT 1 FROM auth_broker_local_providers LIMIT 1",
        ],
    ) {
        SqlitePresence::Present => {
            Some((Auth::SignedIn, Some(format!("{} holds a sign-in", db.display()))))
        }
        SqlitePresence::Empty => {
            Some((Auth::SignedOut, Some(format!("no oh-my-pi sign-in in {}", db.display()))))
        }
        SqlitePresence::Unreadable => None,
    }
}

/// Kiro CLI (`kiro-cli`) auth state: `KIRO_API_KEY`, else a token row in `data.sqlite3` `auth_kv`.
pub(super) fn kiro_auth(
    env: &BTreeMap<String, String>,
    home: &Path,
) -> Option<(Auth, Option<String>)> {
    if var_set(env, "KIRO_API_KEY") {
        return Some((Auth::SignedIn, Some("KIRO_API_KEY is set".into())));
    }
    let candidates = kiro_db_paths(env, home);
    let mut any_unreadable = false;
    for db in &candidates {
        if !db.is_file() {
            continue;
        }
        match sqlite_has_any_row(
            db,
            &["SELECT 1 FROM auth_kv WHERE key LIKE '%:token' AND length(trim(value)) > 2 LIMIT 1"],
        ) {
            SqlitePresence::Present => {
                return Some((Auth::SignedIn, Some(format!("{} holds a sign-in", db.display()))));
            }
            SqlitePresence::Empty => {}
            SqlitePresence::Unreadable => any_unreadable = true,
        }
    }
    if any_unreadable {
        return None;
    }
    let primary = candidates.first()?;
    Some((
        Auth::SignedOut,
        Some(format!("no Kiro sign-in in {} and KIRO_API_KEY is not set", primary.display())),
    ))
}

/// Whether a pi/omp `models.json` configures at least one custom provider (e.g. local Ollama).
pub(super) fn has_custom_models(file: &Path, read_json: fn(&Path) -> Option<Value>) -> bool {
    read_json(file)
        .and_then(|v| v.get("providers")?.as_object().map(|m| !m.is_empty()))
        .unwrap_or(false)
}
