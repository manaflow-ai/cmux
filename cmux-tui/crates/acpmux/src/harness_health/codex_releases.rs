//! Visible models added between two published Codex CLI bundles. A release's catalog is
//! immutable; reuse the saved delta until either version changes. The live provider list
//! still decides what the session can select.
use super::{HarnessHealth, channel::Channel, latest};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;

const CODEX_CATALOG_BASE: &str = "https://raw.githubusercontent.com/openai/codex";

/// Whether `argv` launches the Codex CLI directly (or through a wrapper such as
/// `codex-wrapper app-server`), as distinct from an ACP adapter (`codex-acp`) or a gateway
/// launcher whose `--version` is not Codex CLI's.
pub(super) fn is_codex_cli(argv: &[String], family: &str) -> bool {
    (crate::codex_app_server::is_profile_launch(argv)
        && !crate::codex_app_server::is_profile_launcher(argv))
        || (family == "codex"
            && argv
                .first()
                .and_then(|program| Path::new(program).file_stem())
                .and_then(|stem| stem.to_str())
                .is_some_and(|stem| stem == "codex"))
}

/// Harness ids whose installed `version` changed between two health snapshots.
pub(crate) fn version_changed_harnesses(
    before: &[HarnessHealth],
    after: &[HarnessHealth],
) -> std::collections::BTreeSet<String> {
    after
        .iter()
        .filter(|row| {
            let Some(now) = row.version.as_deref() else { return false };
            before.iter().any(|prev| {
                prev.id == row.id && prev.version.as_deref().is_some_and(|old| old != now)
            })
        })
        .map(|row| row.id.clone())
        .collect()
}

#[cfg(test)]
fn catalog_url(version: &str) -> Option<String> {
    catalog_url_from(CODEX_CATALOG_BASE, version)
}

fn catalog_url_from(base: &str, version: &str) -> Option<String> {
    let parts: Vec<_> = version.split('.').collect();
    if parts.len() != 3
        || parts
            .iter()
            .any(|part| part.parse::<u32>().is_err() || !part.bytes().all(|b| b.is_ascii_digit()))
    {
        return None;
    }
    Some(format!("{base}/rust-v{version}/codex-rs/models-manager/models.json"))
}

fn visible(bundle: &Value) -> Option<BTreeMap<String, String>> {
    let mut models = BTreeMap::new();
    for row in bundle.get("models")?.as_array()? {
        if row.get("visibility")?.as_str()? != "list" {
            continue;
        }
        let id = row.get("slug")?.as_str()?;
        models.insert(
            id.to_owned(),
            row.get("display_name").and_then(Value::as_str).unwrap_or(id).to_owned(),
        );
    }
    (!models.is_empty()).then_some(models)
}

async fn read_from(base: &str, version: &str) -> Option<BTreeMap<String, String>> {
    let value = latest::fetch_json(&catalog_url_from(base, version)?).await.ok()?;
    visible(&value)
}

pub(super) async fn fill(
    rows: &mut [HarnessHealth],
    previous: &[HarnessHealth],
    codex_cli_ids: &HashSet<String>,
) {
    fill_from(rows, previous, codex_cli_ids, CODEX_CATALOG_BASE).await;
}

pub(super) async fn fill_from(
    rows: &mut [HarnessHealth],
    previous: &[HarnessHealth],
    codex_cli_ids: &HashSet<String>,
    base: &str,
) {
    let mut answers: HashMap<(String, String), Option<BTreeMap<String, String>>> = HashMap::new();
    for row in rows {
        let official = matches!(
            (row.channel, row.package.as_deref()),
            (Channel::Npm | Channel::Bun | Channel::Native, Some("@openai/codex"))
                | (Channel::Brew | Channel::BrewCask, Some("codex"))
        ) || (row.channel == Channel::Standalone && codex_cli_ids.contains(&row.id));
        if !row.outdated || !official {
            continue;
        }
        let (Some(old), Some(new)) = (&row.version, &row.latest) else { continue };
        if let Some(saved) = previous.iter().find(|r| {
            r.channel == row.channel
                && r.package == row.package
                && r.version == row.version
                && r.latest == row.latest
                && r.new_codex_models.is_some()
        }) {
            row.new_codex_models = saved.new_codex_models.clone();
            continue;
        }
        let key = (old.clone(), new.clone());
        if let Some(added) = answers.get(&key) {
            row.new_codex_models = added.clone();
            continue;
        }
        let (from, to) = tokio::join!(read_from(base, old), read_from(base, new));
        let added = from.zip(to).map(|(from, mut to)| {
            to.retain(|id, _| !from.contains_key(id));
            to
        });
        row.new_codex_models = added.clone();
        answers.insert(key, added);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "codex_releases_tests.rs"]
mod tests;
