//! The person's spare shapes (ask-30d56720f6): the harnesses and models a person used in the last
//! week, read off their own machine's acpmux `pool-spares.json`, and the Cloud machine's
//! `warm-home` command that warms a spare of each beside the default in the reserved home folder
//! (acpmux `hub/pool/reserved.rs`). Leo, 2026-11-25: "we have a warmed machine that has whtaever
//! we need? whatever model/models? depending on whta the user already set up?".
//!
//! The file is acpmux's (`hub/pool/spare.rs` writes it on each pooled session's use); acpmux's own
//! `spare-shapes` verb answers with [`shapes`] too, so the Mac app (over the app FFI,
//! `cloud_warm_home`) and the verb read it one way. On by default; off when `ACPMUX_SPARE_PERSONAL`
//! is 0, false, off or no ([`enabled`]), and the machine's acpmux checks its own copy of the switch.

use std::path::Path;

use serde::{Deserialize, Serialize};

/// The kill switch, as acpmux names it (`config/pool.rs`).
pub const SWITCH: &str = "ACPMUX_SPARE_PERSONAL";
/// acpmux's file in its home.
pub const FILE: &str = "pool-spares.json";
/// A shape used longer ago than this is not the person's any more.
pub const RECENT_MS: u64 = 7 * 24 * 3600 * 1000;
/// Most shapes one warm-home takes (acpmux `MAX_SHAPES`).
pub const MAX: usize = 4;

/// One harness and model a person used.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Shape {
    pub harness: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preset: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Entry {
    harness: String,
    #[serde(default)]
    preset: Option<String>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    cwd: Option<String>,
    used_at_ms: u64,
}

#[derive(Deserialize)]
struct SpareFile {
    #[serde(default)]
    spares: Vec<Entry>,
}

/// Whether personal spares are on for a switch value (absent: on).
pub fn enabled(switch: Option<&str>) -> bool {
    !switch.is_some_and(|v| {
        matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "off" | "no")
    })
}

/// The shapes in `pool-spares.json`'s bytes at `now_ms`: used in the last week, newest first, at
/// most [`MAX`], folders left out (a Cloud machine warms them in its own reserved folder). A file
/// that does not parse names none.
fn is_ephemeral_cwd(s: &str) -> bool {
    let matches_prefix = |p: &str| s == p || s.strip_prefix(p).is_some_and(|r| r.starts_with('/'));
    if matches_prefix("/tmp")
        || matches_prefix("/private/tmp")
        || matches_prefix("/var/tmp")
        || matches_prefix("/private/var/tmp")
    {
        return true;
    }
    let var_folders =
        s.strip_prefix("/private/var/folders/").or_else(|| s.strip_prefix("/var/folders/"));
    var_folders.is_some_and(|rest| rest.contains("/T/") || rest.ends_with("/T"))
}

pub fn shapes(file: &[u8], now_ms: u64) -> Vec<Shape> {
    let mut list = serde_json::from_slice::<SpareFile>(file).map(|f| f.spares).unwrap_or_default();
    list.retain(|e| {
        now_ms.saturating_sub(e.used_at_ms) <= RECENT_MS
            && !e.cwd.as_deref().is_some_and(is_ephemeral_cwd)
    });
    list.sort_by_key(|entry| std::cmp::Reverse(entry.used_at_ms));
    list.into_iter()
        .take(MAX)
        .map(|e| Shape { harness: e.harness, preset: e.preset, model: e.model })
        .collect()
}

/// [`shapes`] of the file in `acpmux_home` (none when it is missing or the switch is off).
pub fn read(acpmux_home: &Path, now_ms: u64, switch: Option<&str>) -> Vec<Shape> {
    if !enabled(switch) {
        return Vec::new();
    }
    std::fs::read(acpmux_home.join(FILE)).map(|b| shapes(&b, now_ms)).unwrap_or_default()
}

/// A harness id `warm-home` takes: 1 to 64 of `[A-Za-z0-9._-]` (acpmux `parse_shapes`).
fn harness_ok(id: &str) -> bool {
    (1..=64).contains(&id.len())
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// A model `warm-home` takes: 1 to 200 printable characters.
fn model_ok(model: &str) -> bool {
    (1..=200).contains(&model.chars().count()) && !model.chars().any(char::is_control)
}

/// `s` in single quotes for `sh`.
fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// The machine-side command that makes the reserved folder of the machine's first home chat and
/// warms its agent there and a spare of each of `shapes` beside it (`cmux-tui acp --json
/// warm-home --wait --shape HARNESS[:MODEL]`), as the work user when the exec runs as root, as
/// [`crate::machine_route::GUEST`] does. A shape `warm-home` would refuse is left out, so one odd
/// entry never costs the warm; it prints nothing when the machine's cmux-tui predates the verb.
pub fn warm_home_command(shapes: &[Shape]) -> String {
    warm_home_command_with(shapes, &[])
}

/// [`warm_home_command`], first writing the person's `setup` files
/// ([`crate::spare_setup::read`]) as the same user, so the agents it warms start with them.
pub fn warm_home_command_with(shapes: &[Shape], setup: &[crate::spare_setup::SetupFile]) -> String {
    warm_home_command_for(shapes, setup, None)
}

/// [`warm_home_command_with`], also naming the explicit Claude auth choice (`"team"` or `"own"`)
/// a home chat will send on `session/new`, so the warmed Claude matches its `PoolKey.auth`. Falls
/// back to the plain command when an older machine's `cmux-tui` predates the flag.
pub fn warm_home_command_for(
    shapes: &[Shape],
    setup: &[crate::spare_setup::SetupFile],
    claude_auth: Option<&str>,
) -> String {
    let lines = crate::spare_setup::write_lines(setup);
    let write = if lines.is_empty() {
        String::new()
    } else {
        format!("\"$@\" sh -c {} 2>/dev/null; ", quote(&format!("{lines}true")))
    };
    let args: String = shapes
        .iter()
        .filter(|s| harness_ok(&s.harness) && s.model.as_deref().is_none_or(model_ok))
        .take(MAX)
        .map(|s| match &s.model {
            Some(m) => format!(" --shape {}", quote(&format!("{}:{m}", s.harness))),
            None => format!(" --shape {}", quote(&s.harness)),
        })
        .collect();
    let auth_flag = match claude_auth {
        Some("team") => Some("--claude-team-route"),
        Some("own") => Some("--claude-machine-login"),
        _ => None,
    };
    let warm = match auth_flag {
        Some(flag) => format!(
            "\"$@\" \"$c\" acp --json warm-home --wait{args} {flag} 2>/dev/null; \
             rc=$?; [ \"$rc\" = 2 ] && \"$@\" \"$c\" acp --json warm-home --wait{args} 2>/dev/null"
        ),
        None => format!("\"$@\" \"$c\" acp --json warm-home --wait{args} 2>/dev/null"),
    };
    format!(
        "c=/home/cmux/.cmux/bin/cmux-tui; [ -x \"$c\" ] || c=cmux-tui; \
if [ \"$(id -u)\" = 0 ] && id cmux >/dev/null 2>&1; then \
set -- setpriv --reuid=cmux --regid=cmux --init-groups env HOME=/home/cmux USER=cmux LOGNAME=cmux; \
else set --; fi; {write}{warm}; true"
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn file(entries: serde_json::Value) -> Vec<u8> {
        serde_json::to_vec(&json!({ "spares": entries })).unwrap()
    }

    #[test]
    fn the_shapes_are_the_newest_four_of_the_last_week() {
        let day = 24 * 3600 * 1000;
        let now = 30 * day;
        let bytes = file(json!([
            {"harness": "claude", "cwd": "/a", "usedAtMs": now - day},
            {"harness": "codex", "cwd": "/a", "model": "gpt-5.5", "usedAtMs": now - 10},
            {"harness": "old", "cwd": "/a", "usedAtMs": now - 8 * day},
            {"harness": "a", "cwd": "/a", "usedAtMs": now - 2 * day},
            {"harness": "b", "cwd": "/a", "preset": "fast", "usedAtMs": now - 3 * day},
            {"harness": "c", "cwd": "/a", "usedAtMs": now - 4 * day},
        ]));
        let got = shapes(&bytes, now);
        let names: Vec<&str> = got.iter().map(|s| s.harness.as_str()).collect();
        assert_eq!(names, ["codex", "claude", "a", "b"]);
        assert_eq!(got[0].model.as_deref(), Some("gpt-5.5"));
        assert_eq!(got[3].preset.as_deref(), Some("fast"));
        assert!(shapes(b"not json", now).is_empty());
    }

    #[test]
    fn warm_home_without_given_shapes_sends_the_recent_ones() {
        let dir = std::env::temp_dir().join(format!("spare-shapes-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let now = 1_000_000_000;
        std::fs::write(
            dir.join(FILE),
            file(json!([
                {"harness": "codex", "cwd": "/w", "model": "gpt-5.5", "usedAtMs": now - 5},
                {"harness": "claude", "cwd": "/w", "usedAtMs": now - 9},
            ])),
        )
        .unwrap();
        let on = warm_home_command(&read(&dir, now, None));
        assert!(
            on.contains("warm-home --wait --shape 'codex:gpt-5.5' --shape 'claude' 2>/dev/null"),
            "{on}"
        );
        let off = warm_home_command(&read(&dir, now, Some("0")));
        assert!(off.contains("warm-home --wait 2>/dev/null"), "{off}");
        assert!(read(&dir.join("missing"), now, None).is_empty());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    #[cfg(unix)]
    fn the_warm_writes_the_persons_setup_before_its_agents_start() {
        use crate::spare_setup::SetupFile;
        let none = warm_home_command_with(&[], &[]);
        assert_eq!(none, warm_home_command(&[]));
        let cmd = warm_home_command_with(
            &[],
            &[SetupFile { path: ".claude/CLAUDE.md".into(), text: "Use tabs.\n".into() }],
        );
        let write = cmd.find(" sh -c ").expect("writes");
        assert!(write < cmd.find("warm-home").unwrap(), "{cmd}");
        let dir = std::env::temp_dir().join(format!("warm-with-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        // Runs the whole command with the machine home pointed at a temp folder; no cmux-tui
        // there, so the warm itself prints nothing and the command still ends 0.
        let run = cmd.replace("/home/cmux/.claude", &format!("{}/.claude", dir.display()));
        let ok = std::process::Command::new("sh").arg("-c").arg(&run).status().unwrap();
        assert!(ok.success());
        assert_eq!(std::fs::read_to_string(dir.join(".claude/CLAUDE.md")).unwrap(), "Use tabs.\n");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_shape_warm_home_would_refuse_is_left_out_and_quoting_holds() {
        let s = |h: &str, m: Option<&str>| Shape {
            harness: h.into(),
            preset: None,
            model: m.map(Into::into),
        };
        let cmd = warm_home_command(&[
            s("bad id;rm", None),
            s("codex", Some("it's")),
            s("x", Some("a\nb")),
        ]);
        assert!(cmd.contains("--shape 'codex:it'\\''s' 2>/dev/null"), "{cmd}");
        assert!(!cmd.contains("bad id") && !cmd.contains("'x"), "{cmd}");
        assert!(enabled(None) && enabled(Some("1")) && !enabled(Some(" Off ")));
    }

    #[test]
    fn warm_home_claude_auth_emits_flag_with_old_vm_fallback() {
        let shape = [Shape { harness: "claude".into(), preset: None, model: None }];
        let team = warm_home_command_for(&shape, &[], Some("team"));
        assert!(
            team.contains(
                "\"$@\" \"$c\" acp --json warm-home --wait --shape 'claude' --claude-team-route \
                 2>/dev/null; rc=$?; [ \"$rc\" = 2 ] && \"$@\" \"$c\" acp --json warm-home --wait \
                 --shape 'claude' 2>/dev/null; true"
            ),
            "{team}"
        );
        let own = warm_home_command_for(&[], &[], Some("own"));
        assert!(
            own.contains(
                "\"$@\" \"$c\" acp --json warm-home --wait --claude-machine-login 2>/dev/null; \
                 rc=$?; [ \"$rc\" = 2 ] && \"$@\" \"$c\" acp --json warm-home --wait \
                 2>/dev/null; true"
            ),
            "{own}"
        );
        assert_eq!(warm_home_command_for(&shape, &[], None), warm_home_command(&shape));
        assert_eq!(warm_home_command_for(&shape, &[], Some("other")), warm_home_command(&shape));
    }
}
