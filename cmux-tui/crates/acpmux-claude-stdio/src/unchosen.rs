//! Part of `claude_stdio`: the mode a Claude Code chat starts in when nothing chose one.

use super::{MODES, OWN_MODE};
use crate::runtime::LaunchProfile;

/// The mode a Claude Code chat on `profile` starts in when nothing chose one (a pooled spare, a
/// fresh chat acpmux sets no start mode for, such as one at the harness's own start level,
/// Settings > Agents "Harness Default"): Bypass permissions when the profile's argv passes
/// `--dangerously-skip-permissions`, else the person's saved Claude Code "Default permission mode"
/// (`permissions.defaultMode` in its settings.json, `harness_config::claude_default_mode`), else
/// [`OWN_MODE`]. The skip flag is the profile pinning its mode (`hub/start_mode.rs`
/// `profile_sets_mode`), so acpmux sets no start mode over it; spawned with `--permission-mode
/// auto` beside it, such a profile's chat ran in Auto though the composer named Bypass permissions.
/// A `--permission-mode` the argv pins still wins (`spawn_mode`).
///
/// acpmux always passes `--permission-mode`, and Claude Code says of its saved choice "Command
/// line arguments override what you save here": before this read, a Harness Default chat ran in
/// Auto whatever the person saved, so their Claude Code setting was silently dropped in cmux.
pub fn unchosen_mode(profile: LaunchProfile<'_>) -> &'static str {
    let saved = crate::runtime::runtime().claude_default_mode(profile.env);
    unchosen_mode_given(profile, saved.as_deref())
}

/// [`unchosen_mode`] with the person's saved Claude Code default mode given: only a mode Claude
/// Code's menu lists ([`MODES`]) counts, anything else is [`OWN_MODE`].
pub fn unchosen_mode_given(profile: LaunchProfile<'_>, saved: Option<&str>) -> &'static str {
    if profile.argv.iter().any(|a| a == "--dangerously-skip-permissions") {
        return "bypassPermissions";
    }
    saved
        .and_then(|saved| MODES.iter().find(|(id, _, _)| *id == saved).map(|(id, _, _)| *id))
        .unwrap_or(OWN_MODE)
}
