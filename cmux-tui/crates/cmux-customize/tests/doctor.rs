//! The doctor finds, on its own, every file or layer that changes a
//! customization in a way the person may not expect, and each fix runs only
//! when asked (Leo, 2026-11-19: "if there's errant files etc that affect
//! customizations it should be able to automatically tell the user and
//! inform them"). Each test plants the bad file and reads the report.

use std::fs;
use std::path::PathBuf;

use cmux_customize::library::CodeLayer;
use cmux_customize::library::doctor::{Finding, FindingKind, FixKind, Level, Report};
use cmux_customize::library::expire::Expiry;
use cmux_customize::{Customize, Roots};
use serde_json::json;

struct Home {
    dir: tempfile::TempDir,
}

impl Home {
    fn new() -> Home {
        Home { dir: tempfile::tempdir().unwrap() }
    }

    fn customize(&self) -> Customize {
        Customize::open(Roots::under(self.dir.path()))
    }

    fn config(&self, path: &str) -> PathBuf {
        self.dir.path().join("config").join(path)
    }

    fn write(&self, path: &str, text: &str) {
        let file = self.config(path);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, text).unwrap();
    }
}

const NOW: u64 = 1_794_733_200_000;

fn at(now_ms: u64) -> Expiry {
    Expiry { now_ms, app_abi: Some(1), ended: Default::default() }
}

fn key(n: u8) -> String {
    format!("{n:064x}")
}

fn layer(pr: u64, n: u8) -> CodeLayer {
    CodeLayer {
        kind: Default::default(),
        source: String::new(),
        repo: "manaflow-ai/cmux".to_owned(),
        pr,
        title: format!("pr {pr}"),
        head: format!("{n:040x}"),
        base: String::new(),
        web: key(n),
        abi: Some(1),
        needs_build: Vec::new(),
        note: String::new(),
    }
}

fn install(customize: &Customize, n: u8) {
    let dir = customize.layer_dir(&key(n));
    fs::create_dir_all(dir.join("pages")).unwrap();
    fs::write(dir.join("manifest.json"), "{}").unwrap();
}

fn kinds(report: &Report) -> Vec<(FindingKind, String)> {
    report.findings.iter().map(|finding| (finding.kind, finding.id.clone())).collect()
}

fn find<'a>(report: &'a Report, id: &str) -> &'a Finding {
    report
        .findings
        .iter()
        .find(|finding| finding.id == id)
        .unwrap_or_else(|| panic!("no {id} in {:#?}", kinds(report)))
}

#[test]
fn a_clean_customization_has_nothing_to_say() {
    let home = Home::new();
    home.write("cmux-next.json", "{ // mine\n  \"appearance\": { \"density\": \"compact\" } }\n");
    home.write("themes/night.json", "{ \"appearance\": { \"accent\": \"blue\" } }\n");
    home.write("agent-pane/theme.css", ":root { --agent-gap: 4px }\n");
    let report = home.customize().doctor(&at(NOW));
    assert_eq!(kinds(&report), Vec::new());
    assert_eq!(report.line, None);
}

#[test]
fn a_stale_pr_layer_and_a_broken_file_are_both_said_in_one_line() {
    let home = Home::new();
    home.write("themes/night.json", "{\n  \"appearance\": {\n    \"accent\": }\n}\n");
    let customize = home.customize();
    install(&customize, 1);
    customize.library_use_code(layer(45206, 1), vec![], "cli", NOW - 3 * 3_600_000).unwrap();

    let report = customize.doctor(&at(NOW));
    let stale = find(&report, "layer-on:pr-45206");
    assert_eq!(stale.level, Level::Warning);
    assert_eq!(stale.title, "pr-45206 is still on");
    assert!(stale.detail.contains("PR #45206's web pages"), "{}", stale.detail);
    assert!(stale.detail.contains("on 3 hours"), "{}", stale.detail);
    assert_eq!(stale.fixes[0].kind, FixKind::Off);

    let broken = find(&report, "broken:themes/night.json");
    assert_eq!(broken.line, Some(3));
    assert_eq!(broken.place, "themes/night.json:3");
    assert!(broken.path.as_deref().unwrap().ends_with("config/themes/night.json"));
    assert!(broken.detail.contains("last version that loaded"), "{}", broken.detail);

    assert_eq!(
        report.line.as_deref(),
        Some("2 customization problems: pr-45206 is still on; themes/night.json does not load")
    );
}

#[test]
fn turning_a_stale_layer_off_from_the_doctor_is_library_off() {
    let home = Home::new();
    let customize = home.customize();
    install(&customize, 1);
    customize.library_use_code(layer(7, 1), vec![], "cli", NOW - 1000).unwrap();
    let fixed = customize.doctor_fix("layer-on:pr-7", FixKind::Off, &at(NOW), "cli").unwrap();
    assert_eq!(fixed.said, "pr-7 is off; back: cmux customize library on pr-7");
    let listing = customize.library().unwrap();
    assert!(!listing.entries[0].on);
    assert!(customize.doctor(&at(NOW)).findings.iter().all(|f| f.kind != FindingKind::LayerOn));
    // A fix the finding does not offer is refused, and nothing changes.
    let refused = customize.doctor_fix("layer-on:pr-7", FixKind::Off, &at(NOW), "cli");
    assert!(refused.is_err());
}

#[test]
fn a_layer_for_another_web_abi_pins_an_old_build() {
    let home = Home::new();
    let customize = home.customize();
    install(&customize, 1);
    customize.library_use_code(layer(9, 1), vec![], "cli", NOW - 1000).unwrap();
    let report = customize.doctor(&Expiry { app_abi: Some(3), ..at(NOW) });
    let old = find(&report, "old-build:pr-9");
    assert!(old.detail.contains("web ABI 1 and this app has 3"), "{}", old.detail);
}

#[test]
fn a_hand_installed_web_dev_overlay_is_named_and_turned_off_on_request() {
    let home = Home::new();
    let overlay = home.dir.path().join("overlay");
    fs::create_dir_all(&overlay).unwrap();
    fs::write(
        overlay.join("manifest.json"),
        json!({"commit": "01192304abcdef", "abi": 1}).to_string(),
    )
    .unwrap();
    home.write(
        "web-dev.json",
        &json!({"server": "http://127.0.0.1:4200/", "overlay": overlay, "enabled": true})
            .to_string(),
    );
    let customize = home.customize();
    let report = customize.doctor(&at(NOW));
    let found = find(&report, "web-dev-overlay:web-dev.json");
    assert!(found.detail.contains("@01192304"), "{}", found.detail);
    customize.doctor_fix(&found.id, FixKind::Off, &at(NOW), "cli").unwrap();
    let web_dev: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(home.config("web-dev.json")).unwrap()).unwrap();
    assert_eq!(web_dev["enabled"], json!(false));
    assert_eq!(web_dev["server"], json!("http://127.0.0.1:4200/"), "other keys stay");
    assert!(customize.doctor(&at(NOW)).findings.is_empty());
}

#[test]
fn a_layer_folder_no_entry_uses_is_left_over_and_removal_keeps_a_copy() {
    let home = Home::new();
    let customize = home.customize();
    install(&customize, 4);
    let report = customize.doctor(&at(NOW));
    let id = format!("leftover:layers/{}", key(4));
    let leftover = find(&report, &id);
    assert_eq!(leftover.level, Level::Info);
    assert!(leftover.fixes.iter().any(|fix| fix.kind == FixKind::Remove && fix.confirm));
    let fixed = customize.doctor_fix(&id, FixKind::Remove, &at(NOW), "cli").unwrap();
    let kept = PathBuf::from(fixed.kept.unwrap());
    assert!(kept.join("manifest.json").is_file(), "moved, not deleted");
    assert!(!customize.layer_dir(&key(4)).exists());
    assert!(kept.starts_with(home.dir.path().join("state/doctor/removed")));
}

#[test]
fn live_bridge_settings_and_migration_inputs_load_without_a_toast() {
    let home = Home::new();
    let settings = json!({
        "agents": {"desktopBridge": {"enabled": true, "entrypoints": ["claude-desktop"]}},
        "status": {"working": "legacy"},
        "tunable": {"diagnostics": {"focusLog": false}},
        "remote": {"ultraMode": true},
        "appearance.tabBarBackground": "dark",
    });
    home.write("cmux-next.json", &settings.to_string());
    let report = home.customize().doctor_announce(&at(NOW)).unwrap();
    assert_eq!(kinds(&report), Vec::new());
    assert_eq!(report.announce, None);
}

#[test]
fn a_typo_beside_a_live_or_retired_key_still_reports_the_exact_key() {
    let home = Home::new();
    home.write(
        "cmux-next.json",
        &json!({
            "agents.desktopBridge": {"enabled": false, "entrypoint": []},
            "tunable": {"diagnostics": {"focusLog": true, "foucusLog": true}},
        })
        .to_string(),
    );
    let report = home.customize().doctor(&at(NOW));
    assert_eq!(report.findings.len(), 2);
    find(&report, "unknown-key:agents.desktopBridge.entrypoint");
    find(&report, "unknown-key:tunable.diagnostics.foucusLog");
}

#[test]
fn an_unknown_and_a_misspelled_settings_key_are_named_with_their_line() {
    let home = Home::new();
    home.write(
        "cmux-next.json",
        "{\n  \"appearance\": {\n    \"density\": \"compact\",\n    \"acent\": \"blue\"\n  },\n  \"notASection\": 1\n}\n",
    );
    let report = home.customize().doctor(&at(NOW));
    let typo = find(&report, "unknown-key:appearance.acent");
    assert_eq!(typo.title, "appearance.acent is not a setting");
    assert_eq!(typo.line, Some(4));
    assert_eq!(typo.place, "cmux-next.json:4");
    find(&report, "unknown-key:notASection");
    assert!(report.findings.iter().all(|f| f.id != "unknown-key:appearance.density"));
}

#[test]
fn keys_our_own_tools_read_are_not_unknown() {
    // Leo, 2026-11-25, of a toast naming agents.desktopBridge (acpmux reads it): "will this be
    // fixed soon?" Every key file-keys.json names, and anything under it, is someone's.
    let home = Home::new();
    home.write(
        "cmux-next.json",
        r#"{
  "agents": { "desktopBridge": { "enabled": true, "entrypoints": ["codex_desktop"] } },
  "chief.turnHooks": ["x"],
  "chief": { "turnSkills": ["y"] },
  "shortcuts": { "bindings": { "palette": "cmd+k" } },
  "actions": { "test": { "command": "cargo test" } },
  "agents.desktopBridgeTypo": true
}
"#,
    );
    let report = home.customize().doctor(&at(NOW));
    let unknown: Vec<&str> = report
        .findings
        .iter()
        .filter(|f| f.kind == FindingKind::UnknownKey)
        .map(|f| f.id.as_str())
        .collect();
    assert_eq!(unknown, ["unknown-key:agents.desktopBridgeTypo"]);
}

#[test]
fn an_edit_above_a_dismissed_key_keeps_it_dismissed() {
    // A finding's line is not in its fingerprint: an agent's edit above a key moves it, and
    // what the person dismissed stays dismissed (it came back when three keys' lines moved).
    let home = Home::new();
    home.write("cmux-next.json", "{\n  \"mystery\": true\n}\n");
    let customize = home.customize();
    customize.doctor_dismiss("unknown-key:mystery", &at(NOW)).unwrap();
    home.write(
        "cmux-next.json",
        "{\n  \"appearance\": {\n    \"density\": \"compact\"\n  },\n  \"mystery\": true\n}\n",
    );
    let moved = customize.doctor(&at(NOW));
    let mystery = find(&moved, "unknown-key:mystery");
    assert_eq!(mystery.line, Some(5));
    assert!(mystery.dismissed, "the same key on another line is not new");
}

#[test]
fn a_state_file_of_the_old_scheme_says_nothing_again() {
    // doctor.json before version 2 held prints with the line in them: what it announced stays
    // announced, and what it dismissed stays dismissed.
    let home = Home::new();
    home.write("cmux-next.json", "{\n  \"mystery\": true,\n  \"other\": 1\n}\n");
    let customize = home.customize();
    let before = customize.doctor(&at(NOW));
    assert_eq!(before.findings.iter().filter(|f| f.kind == FindingKind::UnknownKey).count(), 2);
    let file = Roots::under(home.dir.path()).state_dir.join("doctor.json");
    fs::create_dir_all(file.parent().unwrap()).unwrap();
    fs::write(
        &file,
        json!({
            "announced": { "unknown-key:mystery": "0123456789abcdef", "unknown-key:other": "0123456789abcdef" },
            "dismissed": { "unknown-key:other": "0123456789abcdef" }
        })
        .to_string(),
    )
    .unwrap();
    let report = customize.doctor_announce(&at(NOW)).unwrap();
    assert_eq!(report.announce, None);
    assert!(find(&report, "unknown-key:other").dismissed);
    let again = customize.doctor(&at(NOW));
    assert!(find(&again, "unknown-key:other").dismissed, "moved over to the new print");
}

#[test]
fn a_theme_that_overrides_a_setting_and_a_missing_theme_are_said() {
    let home = Home::new();
    home.write(
        "cmux-next.json",
        "{\n  \"appearance\": {\n    \"themeFile\": \"night\",\n    \"density\": \"compact\"\n  }\n}\n",
    );
    home.write("themes/night.json", "{ \"appearance\": { \"density\": \"comfortable\" } }\n");
    let customize = home.customize();
    let report = customize.doctor(&at(NOW));
    let shadow = find(&report, "shadowed:theme:appearance.density");
    assert_eq!(shadow.title, "Theme night overrides your appearance.density");
    assert_eq!(shadow.line, Some(4));

    home.write("cmux-next.json", "{ \"appearance\": { \"themeFile\": \"gone\" } }\n");
    let report = customize.doctor(&at(NOW));
    let missing = find(&report, "broken:themes/gone.json");
    assert_eq!(missing.title, "Theme gone is not there");
}

#[test]
fn files_in_the_wrong_folder_or_with_the_wrong_name_are_found() {
    let home = Home::new();
    home.write("theme.css", ":root {}\n");
    home.write("agentpane/theme.css", ":root {}\n");
    home.write("night.json", "{ \"colors\": { \"background\": \"#000000\" } }\n");
    home.write("themes/dusk.jsonc", "{ \"appearance\": {} }\n");
    home.write("themes/old/dawn.json", "{}\n");
    home.write("automations/backup.json", "{}\n");
    let report = home.customize().doctor(&at(NOW));
    let pane = find(&report, "wrong-folder:agentpane/theme.css");
    assert!(pane.detail.contains("agent-pane/theme.css"), "{}", pane.detail);
    find(&report, "wrong-folder:theme.css");
    find(&report, "wrong-folder:night.json");
    find(&report, "ignored:themes/dusk.jsonc");
    find(&report, "wrong-folder:themes/old/dawn.json");
    let automation = find(&report, "wrong-folder:automations/backup.json");
    assert!(automation.detail.contains("backup/automation.json"), "{}", automation.detail);
}

#[test]
fn announce_says_each_finding_once_and_again_when_it_changes() {
    let home = Home::new();
    home.write("themes/night.json", "{ \"appearance\": }\n");
    let customize = home.customize();
    let first = customize.doctor_announce(&at(NOW)).unwrap();
    assert_eq!(first.announce.as_deref(), Some("Customization: themes/night.json does not load"));
    let again = customize.doctor_announce(&at(NOW)).unwrap();
    assert_eq!(again.announce, None, "nothing new");
    assert!(again.line.is_some(), "still listed");
    // The same problem on another line is not new (its line is not in its fingerprint).
    home.write("themes/night.json", "{\n\n  \"appearance\": }\n");
    let moved = customize.doctor_announce(&at(NOW)).unwrap();
    assert_eq!(moved.announce, None, "moved, not changed: {:?}", moved.findings);
    home.write("themes/dawn.json", "{ \"appearance\": }\n");
    let changed = customize.doctor_announce(&at(NOW)).unwrap();
    assert!(changed.announce.is_some(), "a different problem is new: {:?}", changed.findings);
}

#[test]
fn moving_a_misspelling_keeps_its_new_line_and_its_identity() {
    let home = Home::new();
    let customize = home.customize();
    let id = "unknown-key:appearance.acent";
    home.write("cmux-next.json", "{\"appearance\": {\"acent\": \"red\"}}");
    // A misspelling is information, never a toast (#55870).
    let first = customize.doctor_announce(&at(NOW)).unwrap();
    assert_eq!(first.announce, None);
    home.write("cmux-next.json", "{\n  // moved\n  \"appearance\": {\"acent\": \"red\"}\n}");
    let moved = customize.doctor_announce(&at(NOW)).unwrap();
    assert_eq!(find(&moved, id).line, Some(3));
    assert_eq!(find(&moved, id).fingerprint, find(&first, id).fingerprint);
    assert_eq!(moved.announce, None);
    customize.doctor_dismiss(id, &at(NOW)).unwrap();
    home.write("cmux-next.json", "{\"appearance\": {\"acent\": \"red\"}}");
    assert!(find(&customize.doctor(&at(NOW)), id).dismissed);

    // Older builds saved a hash containing the line. An upgrade must honor it too.
    let state = home.dir.path().join("state/doctor.json");
    fs::write(
        state,
        json!({"announced": {id: "aa00000000000001"}, "dismissed": {id: "aa00000000000001"}})
            .to_string(),
    )
    .unwrap();
    let upgraded = customize.doctor_announce(&at(NOW)).unwrap();
    assert!(find(&upgraded, id).dismissed);
    assert_eq!(upgraded.announce, None);
}

#[test]
fn a_dismissed_finding_stays_listed_but_leaves_the_notice_until_it_changes() {
    let home = Home::new();
    home.write("cmux-next.json", "{ \"mystery\": true }\n");
    let customize = home.customize();
    let report = customize.doctor_dismiss("unknown-key:mystery", &at(NOW)).unwrap();
    assert!(find(&report, "unknown-key:mystery").dismissed);
    assert_eq!(report.line, None);
    assert_eq!(customize.doctor_announce(&at(NOW)).unwrap().announce, None);
    assert!(customize.doctor_dismiss("unknown-key:nothing", &at(NOW)).is_err());
}

#[test]
fn the_doctor_changes_nothing_on_its_own() {
    let home = Home::new();
    home.write("cmux-next.json", "{ \"mystery\": true }\n");
    home.write("theme.css", ":root {}\n");
    let customize = home.customize();
    install(&customize, 1);
    customize.library_use_code(layer(1, 1), vec![], "cli", NOW - 1000).unwrap();
    let before = snapshot(home.dir.path());
    customize.doctor(&at(NOW));
    assert_eq!(snapshot(home.dir.path()), before);
}

fn snapshot(root: &std::path::Path) -> Vec<(PathBuf, Vec<u8>)> {
    let mut out = Vec::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(dir) = pending.pop() {
        for entry in fs::read_dir(dir).unwrap().flatten() {
            let path = entry.path();
            if path.is_dir() {
                pending.push(path);
            } else {
                out.push((path.clone(), fs::read(&path).unwrap()));
            }
        }
    }
    out.sort();
    out
}

/// Leo, 2026-11-19: "make sure you can recover and stuff. for all customizations".
#[test]
fn a_broken_file_is_restored_from_its_last_version_that_loaded() {
    let home = Home::new();
    home.write("themes/night.json", "{ \"appearance\": { \"accent\": \"blue\" } }\n");
    let customize = home.customize();
    customize.ensure_baseline(NOW - 10).unwrap();
    home.write("themes/night.json", "{ \"appearance\": { \"accent\": }\n");
    let report = customize.doctor(&at(NOW));
    let broken = find(&report, "broken:themes/night.json");
    assert_eq!(broken.fixes[0].kind, FixKind::Restore);
    assert!(broken.fixes[0].confirm);
    let fixed = customize.doctor_fix(&broken.id, FixKind::Restore, &at(NOW), "cli").unwrap();
    assert!(
        fixed.said.starts_with("put back themes/night.json from generation 1"),
        "{}",
        fixed.said
    );
    assert_eq!(
        fs::read_to_string(home.config("themes/night.json")).unwrap(),
        "{ \"appearance\": { \"accent\": \"blue\" } }\n"
    );
    let removed = home.dir.path().join("state/doctor/removed");
    let kept: Vec<_> = fs::read_dir(&removed).unwrap().flatten().collect();
    assert_eq!(kept.len(), 1, "the broken text is kept");
    assert!(customize.doctor(&at(NOW)).findings.is_empty());
}

#[test]
fn recover_turns_every_layer_off_and_puts_back_the_newest_setup_that_loads() {
    let home = Home::new();
    home.write("cmux-next.json", "{ \"appearance\": { \"density\": \"compact\" } }\n");
    let customize = home.customize();
    customize.ensure_baseline(NOW - 100).unwrap();
    install(&customize, 1);
    customize.library_use_code(layer(45206, 1), vec![], "cli", NOW - 50).unwrap();
    home.write("cmux-next.json", "{ \"appearance\": { \"density\": }\n");
    home.write("themes/new.json", "not json\n");

    let plan = customize.doctor(&at(NOW)).recover.expect("a plan");
    assert_eq!(plan.layers, vec!["pr-45206".to_owned()]);
    assert!(plan.generation.is_some());
    assert!(
        plan.said.starts_with("Recover turns pr-45206 off, puts back generation"),
        "{}",
        plan.said
    );

    let recovery = customize.doctor_recover(&at(NOW), "cli").unwrap();
    assert_eq!(recovery.turned_off, vec!["pr-45206".to_owned()]);
    let kept = recovery.kept_as.expect("what was live is kept");
    assert_eq!(
        fs::read_to_string(home.config("cmux-next.json")).unwrap(),
        "{ \"appearance\": { \"density\": \"compact\" } }\n"
    );
    let after = customize.doctor(&at(NOW));
    assert_eq!(after.recover, None);
    assert!(after.findings.iter().all(|f| f.level != Level::Warning), "{:#?}", kinds(&after));
    // Nothing was lost: the broken setup is one rollback away.
    customize.rollback(Some(kept), "cli", NOW + 1).unwrap();
    assert_eq!(fs::read_to_string(home.config("themes/new.json")).unwrap(), "not json\n");
}

/// Leo, 2026-11-19: "as in like random json that is affecthing things outside of typically expected settings too".
#[test]
fn json_outside_the_usual_settings_names_what_it_sets_and_random_json_is_named_unread() {
    let home = Home::new();
    home.write("cmux-tui.json", "{ \"theme\": \"dracula\", \"chrome\": { \"tabs\": false } }\n");
    home.write("harnesses/mine.toml", "command = \"my-agent\"\n");
    home.write("agent-pane/layout.json", "{ \"quickActions\": [ }\n");
    home.write("agent-pane/registry.js", "export default {}\n");
    home.write("cmux.json", "{ \"agents\": { \"harnesses\": { \"old-claude\": {} } } }\n");
    home.write("cmux-next.json", r#"{ "agents": { "harnesses": { "new-agent": {} } } }"#);
    home.write("classic-ghostty/config.ghostty", "font-size = 17\n");
    home.write("leftover-settings.json", "{ \"appearance\": { \"density\": \"compact\" } }\n");
    home.write("server.json", "{ \"token\": \"secret\" }\n");
    // The records cmux itself keeps beside cmux-next.json are not stray (the toast called them
    // "not a cmux file").
    home.write("cmux-next.json.defaults-forgotten.json", "{ \"forgotten\": [] }\n");
    home.write("cmux-next.json.defaults-restored.json", "{ \"restored\": [] }\n");
    home.write("cmux-next.json.classic-imported.json", "{ \"config\": [] }\n");
    let report = home.customize().doctor(&at(NOW));
    assert!(
        report.findings.iter().all(|f| !f.id.contains("defaults-forgotten")
            && !f.id.contains("defaults-restored")
            && !f.id.contains("classic-imported")),
        "{:#?}",
        report.findings.iter().map(|f| &f.id).collect::<Vec<_>>()
    );
    let daemon = find(&report, "override:cmux-tui.json");
    assert_eq!(daemon.title, "cmux-tui.json sets chrome, theme");
    find(&report, "override:harnesses");
    let layout = find(&report, "broken:agent-pane/layout.json");
    assert_eq!(layout.level, Level::Warning);
    find(&report, "override:agent-pane/registry.js");
    let harnesses = find(&report, "override:settings#agents.harnesses");
    assert!(harnesses.title.ends_with("new-agent"), "{}", harnesses.title);
    assert!(report.findings.iter().all(|finding| !finding.title.contains("old-claude")));
    find(&report, "override:ghostty:config.ghostty");
    let random = find(&report, "ignored:leftover-settings.json");
    assert!(random.detail.contains("cmux-next.json"), "{}", random.detail);
    assert!(
        report.findings.iter().all(|f| !f.id.contains("server.json")),
        "secrets are never read"
    );
}

/// Records are written beside the resolved target when the settings file is a symlink.
#[cfg(unix)]
#[test]
fn linked_settings_records_are_not_named_as_stray_json() {
    let home = Home::new();
    home.write("active.json", "{ \"appearance\": { \"density\": \"compact\" } }\n");
    std::os::unix::fs::symlink("active.json", home.config("cmux-next.json")).unwrap();
    home.write("active.json.defaults-forgotten.json", "{ \"forgotten\": [] }\n");
    home.write("active.json.defaults-restored.json", "{ \"restored\": [] }\n");
    home.write("other.json.defaults-forgotten.json", "{ \"other\": [] }\n");

    let report = home.customize().doctor(&at(NOW));
    assert!(
        report.findings.iter().all(|finding| {
            !finding.id.contains("active.json.defaults-forgotten")
                && !finding.id.contains("active.json.defaults-restored")
        }),
        "{:#?}",
        report.findings.iter().map(|finding| &finding.id).collect::<Vec<_>>()
    );
    assert!(report.findings.iter().all(|finding| finding.id != "ignored:active.json"));
    find(&report, "ignored:other.json.defaults-forgotten.json");
}

#[cfg(unix)]
#[test]
fn a_settings_target_outside_config_does_not_hide_local_files_with_the_same_names() {
    let home = Home::new();
    let target = home.dir.path().join("active.json");
    fs::write(&target, "{}").unwrap();
    home.write("active.json", "{}");
    home.write("active.json.defaults-forgotten.json", "{}");
    home.write("cmux-next.json.personal.json", "{}");
    std::os::unix::fs::symlink(target, home.config("cmux-next.json")).unwrap();

    let report = home.customize().doctor(&at(NOW));
    find(&report, "ignored:active.json");
    find(&report, "ignored:active.json.defaults-forgotten.json");
    find(&report, "ignored:cmux-next.json.personal.json");
}

/// Leo, 2026-11-25, on "Customization: presence is not a setting" and "50 things change your customization: You are
/// not following the default for sidebar.priorityView.shown and 49 more": "what is this and why is it so ugly". Your
/// own values are not problems, and info findings (an unknown key, a stray file) are listed but never counted or
/// toasted.
#[test]
fn your_own_values_and_info_findings_are_never_problems_or_toasts() {
    let home = Home::new();
    home.write(
        "cmux-next.json",
        "{\n  \"appearance\": { \"surfaces\": { \"splitDivider\": { \"opacity\": 0 } }, \"density\": \"spacious\" },\n  \"sidebar\": { \"priorityView\": { \"shown\": false } },\n  \"mystery\": { \"live\": true }\n}\n",
    );
    home.write("dock.json", "{ \"items\": [] }\n");
    let customize = home.customize();
    let report = customize.doctor_announce(&at(NOW)).unwrap();
    assert!(
        report.findings.iter().all(|f| !f.title.contains("not following the default")),
        "{:#?}",
        kinds(&report)
    );
    find(&report, "unknown-key:mystery");
    find(&report, "ignored:dock.json");
    assert!(report.findings.iter().all(|f| f.level == Level::Info), "{:#?}", kinds(&report));
    assert_eq!(report.line, None, "nothing is broken");
    assert_eq!(report.announce, None, "an info finding never toasts");

    // A broken file next to them is the one problem counted and toasted.
    home.write("themes/night.json", "{ \"appearance\": { \"accent\": }\n");
    let report = customize.doctor_announce(&at(NOW)).unwrap();
    assert_eq!(report.line.as_deref(), Some("Customization: themes/night.json does not load"));
    assert_eq!(report.announce, report.line);
}

/// A settings file linked into a dotfiles repo stays linked after Restore.
#[cfg(unix)]
#[test]
fn fixes_write_through_a_linked_settings_file_and_never_open_credentials() {
    let home = Home::new();
    let dotfiles = home.dir.path().join("dotfiles");
    fs::create_dir_all(&dotfiles).unwrap();
    let customize = home.customize();

    // Restore: the broken text is copied aside, the link is written through.
    home.write("themes/night.json", "{ \"appearance\": { \"accent\": \"blue\" } }\n");
    customize.ensure_baseline(NOW).unwrap();
    let theme_real = dotfiles.join("night.json");
    fs::write(&theme_real, "{ \"appearance\": { \"accent\": }\n").unwrap();
    fs::remove_file(home.config("themes/night.json")).unwrap();
    std::os::unix::fs::symlink(&theme_real, home.config("themes/night.json")).unwrap();
    customize
        .doctor_fix("broken:themes/night.json", FixKind::Restore, &at(NOW + 1), "cli")
        .unwrap();
    assert!(
        fs::symlink_metadata(home.config("themes/night.json")).unwrap().file_type().is_symlink()
    );
    assert_eq!(
        fs::read_to_string(&theme_real).unwrap(),
        "{ \"appearance\": { \"accent\": \"blue\" } }\n"
    );

    // A file named like a credential is never read, so even one shaped like a theme is not named.
    home.write("github-token.json", "{ \"colors\": { \"background\": \"#000000\" } }\n");
    let report = customize.doctor(&at(NOW + 2));
    assert!(
        report.findings.iter().all(|f| !f.id.contains("github-token")),
        "{:#?}",
        kinds(&report)
    );
}
