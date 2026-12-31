//! Claude Code model id normalization and `system/init` model reconciliation.

use tokio::sync::Mutex;

/// The model id Claude Code accepts for `value`. A versioned family name
/// without the `claude-` prefix (`opus-5-5`, `sonnet-5-5[1m]`) is not a
/// Claude Code alias: Claude Code sends it to the API as typed and every turn
/// fails with "There's an issue with the selected model (opus-5-5)". It takes
/// the prefix, as the live list's `launch_id` does. Bare aliases (`opus`,
/// `opusplan`), full ids and other providers' names pass unchanged. Any other spelling of a
/// catalog id (`fable-5.2`, `Fable 5.2`) is that id (`model_catalog.rs`): Claude Code refused
/// `fable-5.2` with `unrecognized_model`.
pub fn model_id(value: &str) -> String {
    let value = value.trim();
    if let Some(found) = crate::model_catalog::bundled_harness("claude")
        .and_then(|entry| crate::model_catalog::canonical_model(&entry, value).ok())
        .filter(|c| c.changed())
    {
        return found.model;
    }
    let versioned = ["opus-", "sonnet-", "haiku-", "fable-"].iter().any(|family| {
        value
            .strip_prefix(family)
            .is_some_and(|rest| rest.starts_with(|c: char| c.is_ascii_digit()))
    });
    if versioned { format!("claude-{value}") } else { value.to_owned() }
}

/// Updates the session's model from Claude Code's `system/init`, keeping a requested `[1m]`
/// context window when `init` reports the same release (or alias release) without it.
pub(crate) async fn apply_init(slot: &Mutex<String>, reported: &str) {
    let mut model = slot.lock().await;
    *model = init_model(&model, reported);
}

/// The session's model once Claude Code's `init` names what it runs (`reported`): that model,
/// with the 1M context window the session asked for (`current`), as long as `reported` is the
/// same model or a release of that alias. `init` names the release without the `[1m]`
/// (`claude-fable-5-2` for a chat started on `claude-fable-5-2[1m]`), and taking it as it came
/// dropped the 1M window from the session's model option: the picker then found no row for the
/// chat's model and listed its raw id, and a respawn would start Claude Code without the 1M window.
pub(crate) fn init_model(current: &str, reported: &str) -> String {
    let (asked, wide) = split_one_million(current);
    let (base, reported_wide) = split_one_million(reported);
    if wide && !reported_wide && !base.is_empty() && same_model_or_alias(asked, base) {
        format!("{base}[1m]")
    } else {
        reported.to_owned()
    }
}

/// Whether `reported` is the release `asked` requested: the same id (or a dated snapshot of it),
/// or a `claude-<alias>-...` release of a bare family alias (`opus` -> `claude-opus-5-5`).
fn same_model_or_alias(asked: &str, reported: &str) -> bool {
    let asked = asked.trim().to_ascii_lowercase();
    let reported = reported.trim().to_ascii_lowercase();
    if asked.is_empty() || reported.is_empty() {
        return false;
    }
    if asked == reported || reported.strip_prefix(&asked).is_some_and(|rest| rest.starts_with('-'))
    {
        return true;
    }
    let canonical = model_id(&asked).to_ascii_lowercase();
    if canonical == reported
        || reported.strip_prefix(&canonical).is_some_and(|rest| rest.starts_with('-'))
    {
        return true;
    }
    asked.chars().all(|c| c.is_ascii_alphabetic())
        && (reported.starts_with(&format!("claude-{asked}-"))
            || reported.starts_with(&format!("{asked}-")))
}

/// `opus[1m]` -> (`opus`, true).
fn split_one_million(value: &str) -> (&str, bool) {
    match value.strip_suffix("[1m]").or_else(|| value.strip_suffix("[1M]")) {
        Some(base) => (base, true),
        None => (value, false),
    }
}
