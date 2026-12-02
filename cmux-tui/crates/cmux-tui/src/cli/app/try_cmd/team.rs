//! Team-signing enforcement for `cmux app try`: a Team-signed `.app` bundle never
//! receives ad-hoc binaries (whole-app or daemon-only, channel or direct commit/PR/branch).

use std::path::{Path, PathBuf};

use serde_json::Value;

use super::live::{self, Change, Wanted};
use super::{Live, Plan};

/// The app bundle's main executable (`Contents/MacOS/<CFBundleExecutable>`), when Info.plist names one.
fn app_executable(app: &Path) -> Option<PathBuf> {
    let info = plist::Value::from_file(app.join("Contents/Info.plist")).ok()?;
    let name = info.as_dictionary()?.get("CFBundleExecutable")?.as_string()?.trim();
    (!name.is_empty() && !name.contains('/') && !name.contains('\\') && name != "." && name != "..")
        .then(|| app.join("Contents/MacOS").join(name))
}

fn same_app(left: &Path, right: &Path) -> bool {
    left == right || matches!((left.canonicalize(), right.canonicalize()), (Ok(l), Ok(r)) if l == r)
}

/// The Apple Team ID signing `app`, `Ok(None)` for an ad-hoc or unsigned app (or a test fixture
/// without a `Contents/MacOS` executable). Fails closed if an existing main executable's signature
/// cannot be read, or if a Team-signed CLI targets its own bundle with no readable Team ID.
pub(super) fn required_app_team(app: &Path) -> Result<Option<String>, String> {
    if let Some(exe) = app_executable(app)
        && exe.is_file()
        && let Some(team) = cmux_link::app_caller::path_team_id(&exe)
            .map_err(|error| format!("cannot read code signature of {}: {error}", exe.display()))?
    {
        return Ok(Some(team));
    }
    if cmux_link::app_caller::signed_app_build()
        && let Ok(own_exe) = cmux_link::app_caller::own_executable()
        && let Some(own_app) = crate::app_identity::containing_app_bundle(&own_exe)
        && same_app(&own_app, app)
    {
        let team = cmux_link::app_caller::own_team_id()?.ok_or_else(|| {
            format!("{}: this build is Team-signed but has no readable Team ID", app.display())
        })?;
        return Ok(Some(team));
    }
    Ok(None)
}

/// Checks `completion`'s Team ID against `expected_team` before resolving the tree's Team-signed set.
pub(super) fn team_signed_for(
    files: Vec<Wanted>,
    tree_key: &str,
    completion: &Value,
    base: &str,
    expected_team: &str,
) -> Result<Vec<Wanted>, String> {
    let got = completion.get("team").and_then(Value::as_str);
    if got != Some(expected_team) {
        return Err(format!(
            "the Team-signed set of tree {tree_key} is signed by {}, not {expected_team}",
            got.unwrap_or("an unknown team")
        ));
    }
    live::team_signed(files, tree_key, completion, base)
}

/// `files` from the tree's Team-signed set the live file names (`tree_key`), else why not.
fn team_files(
    files: Vec<Wanted>,
    live: &Live,
    base: &str,
    expected_team: &str,
) -> Result<Vec<Wanted>, String> {
    let Live::Found(payload) = live else {
        return Err("the live file is missing".to_owned());
    };
    let key = live::tree_key(payload.tree_key.as_deref()).ok_or(
        "this Team-signed app takes only a Team-signed build, and the live file names no tree",
    )?;
    let body = live::get_small(&live::team_signed_url(base, key), live::LIVE_MAX_BYTES)?
        .ok_or_else(|| format!("tree {key} has no Team-signed set yet"))?;
    let completion: Value = serde_json::from_slice(&body)
        .map_err(|error| format!("the Team-signed set of tree {key}: {error}"))?;
    team_signed_for(files, key, &completion, base, expected_team)
}

/// Resolves the live payload for a Team-signed `app` (team `team`): replaces the ad-hoc `files`
/// with the tree's Team-signed set signed by `team`, or returns an error explaining why the live
/// path is refused so an ad-hoc binary is never planned or swapped into a signed app bundle.
pub(super) fn resolve_team_live(
    live: &Live,
    app_commit: Option<&str>,
    base: &str,
    app: &Path,
    team: &str,
) -> Result<Option<Vec<Wanted>>, String> {
    let (Live::Found(payload), Some(app_commit)) = (live, app_commit) else {
        return Ok(None);
    };
    if !live::takes(live::daemon_list(&payload.daemon_from, &payload.live_from), app_commit) {
        return Ok(None);
    }
    let files = live::wanted(payload, base)?;
    team_files(files, live, base, team).map(Some).map_err(|why| {
        format!(
            "{} is Team-signed ({team}) and will not take ad-hoc binaries ({why}); \
             use `cmux app try .` for a side copy or wait for a Team-signed build",
            app.display()
        )
    })
}

/// Prepares `live` for `target_team`: returns `(live, team_wanted)`, turning `live` into
/// `Live::Refused` if a Team-signed app has no matching Team-signed set.
pub(super) fn prepare_live(
    mut live: Live,
    app_commit: Option<&str>,
    base: &str,
    app: &Path,
    target_team: Option<&str>,
) -> (Live, Option<Vec<Wanted>>) {
    let Some(team) = target_team else {
        return (live, None);
    };
    match resolve_team_live(&live, app_commit, base, app, team) {
        Ok(files) => (live, files),
        Err(why) => {
            live = Live::Refused(why);
            (live, None)
        }
    }
}

/// Replaces `Plan::Live`'s file list with the pre-resolved Team-signed set when one was required.
pub(super) fn apply_team_files(plan: Plan, team_wanted: Option<&[Wanted]>) -> Plan {
    match (plan, team_wanted) {
        (Plan::Live { helper, scope, .. }, Some(files)) => {
            Plan::Live { files: files.to_vec(), helper, scope }
        }
        (plan, _) => plan,
    }
}

/// Refuses a file not validly signed with `team`.
pub(super) fn verify_team(path: &Path, team: &str) -> Result<(), String> {
    cmux_link::app_caller::path_signed_by_team(path, team).map_err(|error| {
        format!("{}: not signed by this app's team {team} ({error})", path.display())
    })
}

/// Verifies every destination binary of `changes` against `app`'s Team ID (when Team-signed).
pub(super) fn verify_undo_changes(
    app: &Path,
    changes: &[Change],
) -> Result<(), (&'static str, String)> {
    let target_team = required_app_team(app).map_err(|error| ("try.signing", error))?;
    if let Some(team) = target_team.as_deref() {
        for change in changes {
            if let Some((path, _)) = &change.to {
                verify_team(path, team).map_err(|error| ("try.undo_refused", error))?;
            }
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "team_tests.rs"]
mod tests;
