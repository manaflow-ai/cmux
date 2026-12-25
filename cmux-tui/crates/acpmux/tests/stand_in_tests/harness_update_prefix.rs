//! Updates must target the installation that the owner detected, including
//! multiple copies of a fork under different npm prefixes. Only stand-in
//! package managers run here; no npm, registry or installed CLI is touched.
#![cfg(unix)]

use acpmux::harness_health::channel::{Channel, Install, detect, update_plan};
use acpmux::harness_health::{HarnessHealth, HealthService};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

struct Scratch(tempfile::TempDir);
impl Scratch {
    fn new(name: &str) -> Self {
        let root = tempfile::Builder::new()
            .prefix(&format!("acpmux-update-prefix-{name}-"))
            .tempdir()
            .expect("create an isolated npm update fixture directory");
        Self(root)
    }

    fn path(&self) -> &Path {
        self.0.path()
    }

    fn manager(&self, default: &Path) -> PathBuf {
        let program = self.path().join("npm");
        let default = serde_json::to_string(&default.to_str().unwrap()).unwrap();
        std::fs::write(
            &program,
            format!(
                "#!/usr/bin/env python3\nimport pathlib, sys\nargs = sys.argv[1:]\nprefix = args[args.index('--prefix') + 1] if '--prefix' in args else {default}\npathlib.Path(prefix, 'updated').write_text(args[-1])\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        program
    }

    fn install(&self, prefix: &Path) -> (Install, PathBuf) {
        let real = prefix.join("lib/node_modules/@manaflow-ai/codex/bin/codex.js");
        std::fs::create_dir_all(real.parent().unwrap()).unwrap();
        let install = detect("codex", Some(&real), self.path());
        assert_eq!(install.channel, Channel::Npm);
        assert_eq!(install.package.as_deref(), Some("@manaflow-ai/codex"));
        (install, real)
    }
}

#[test]
fn cmux_next_harness_health_npm_update_scratch_roots_are_isolated() {
    let first = Scratch::new("same-name");
    let marker = first.path().join("updated");
    std::fs::write(&marker, "first").expect("write first fixture marker");

    let second = Scratch::new("same-name");
    assert_ne!(first.path(), second.path(), "same-name fixtures need distinct roots");
    assert!(!second.path().join("updated").exists(), "a new root inherited a stale marker");
    let second_root = second.path().to_path_buf();
    drop(first);
    assert!(second_root.is_dir(), "dropping one fixture removed another fixture");
    drop(second);
    assert!(!second_root.exists(), "fixture root was not cleaned up");
}

#[test]
fn cmux_next_harness_health_npm_update_targets_the_detected_prefix_and_fork() {
    let root = Scratch::new("selected");
    let default = root.path().join("shell-default");
    std::fs::create_dir_all(&default).unwrap();
    let manager = root.manager(&default);
    for name in ["node-v22", "node prefix with spaces", "node-'quoted-λ"] {
        let prefix = root.path().join(name);
        let (install, real) = root.install(&prefix);
        let plan = update_plan(&install, Some(&real), Some(&real), root.path()).unwrap();
        // Execute the production plan's arguments with a hermetic package
        // manager that records the target. The user's npm never runs.
        let status = Command::new(&manager).args(&plan.argv[1..]).status();
        assert!(
            matches!(&status, Ok(exit) if exit.success()),
            "stand-in npm at {manager:?} failed for prefix {prefix:?}: {status:?}"
        );
        assert_eq!(
            std::fs::read_to_string(prefix.join("updated")).ok().as_deref(),
            Some("@manaflow-ai/codex@latest"),
            "the detected installation must receive its own fork update"
        );
        assert!(!default.join("updated").exists(), "the shell's other npm prefix was updated");
    }
}

#[test]
fn cmux_next_harness_health_npm_update_refuses_an_unknown_or_invalid_target() {
    let root = Scratch::new("unknown");
    for writes in
        [None, Some(PathBuf::from("relative/lib/node_modules")), Some(root.path().join("other"))]
    {
        let install =
            Install { channel: Channel::Npm, package: Some("@manaflow-ai/codex".into()), writes };
        assert!(
            update_plan(&install, None, None, root.path()).is_none(),
            "an unknown target must not fall back to the current npm prefix"
        );
    }
}

#[tokio::test]
async fn cmux_next_harness_health_npm_update_keeps_distinct_installations_in_a_batch() {
    let root = Scratch::new("batch");
    let default = root.path().join("shell-default");
    std::fs::create_dir_all(&default).unwrap();
    let manager = root.manager(&default);
    let mut rows = Vec::new();
    for id in ["node-v20", "node-v22"] {
        let prefix = root.path().join(id);
        let (install, real) = root.install(&prefix);
        let mut plan = update_plan(&install, Some(&real), Some(&real), root.path()).unwrap();
        plan.argv[0] = manager.to_str().unwrap().to_owned();
        rows.push(
            serde_json::from_value::<HarnessHealth>(json!({
                "id":id, "program":"codex", "path":real, "channel":"npm",
                "package":"@manaflow-ai/codex", "version":"1.0.0", "latest":"2.0.0",
                "outdated":true, "auth":"unknown", "checkedAt":1, "update":plan
            }))
            .unwrap(),
        );
    }
    let service = HealthService::new();
    let (_, outcomes) = service.run_updates(async { rows }, None).await;
    assert_eq!(outcomes.len(), 2);
    for id in ["node-v20", "node-v22"] {
        assert!(root.path().join(id).join("updated").exists(), "{id} was incorrectly deduplicated");
    }
    assert!(!default.join("updated").exists());
}

#[test]
fn cmux_next_harness_health_npm_update_leaves_brew_plans_unchanged() {
    let home = Path::new("/home/user");
    for (channel, package, expected) in [
        (Channel::Brew, "codex", vec!["brew", "upgrade", "codex"]),
        (Channel::BrewCask, "codex", vec!["brew", "upgrade", "--cask", "codex"]),
    ] {
        let install = Install { channel, package: Some(package.into()), writes: None };
        assert_eq!(update_plan(&install, None, None, home).unwrap().argv, expected);
    }
}

#[test]
fn cmux_next_harness_health_npm_update_refuses_legacy_or_mismatched_cached_plans() {
    use acpmux::harness_health::auto::updatable;
    let root = Scratch::new("saved");
    let prefix = root.path().join("selected");
    let (install, real) = root.install(&prefix);
    let plan = update_plan(&install, Some(&real), Some(&real), root.path()).unwrap();
    let mut row = serde_json::from_value::<HarnessHealth>(json!({
        "id":"fork", "program":"codex", "path":real, "channel":"npm",
        "package":"@manaflow-ai/codex", "version":"1.0.0", "latest":"2.0.0",
        "outdated":true, "auth":"unknown", "checkedAt":1, "update":plan
    }))
    .unwrap();
    let original = row.update.as_ref().unwrap().argv.clone();
    assert_eq!(updatable(&row), Some(original.clone()));
    for argv in [
        vec!["npm", "install", "-g", "@manaflow-ai/codex@latest"],
        vec!["npm", "install", "-g", "--prefix", "relative", "@manaflow-ai/codex@latest"],
        vec!["npm", "install", "-g", "--prefix", "/tmp/../other", "@manaflow-ai/codex@latest"],
        vec!["npm", "install", "-g", "--prefix", "/tmp/other", "@openai/codex@latest"],
    ] {
        row.update.as_mut().unwrap().argv = argv.into_iter().map(str::to_owned).collect();
        assert!(
            updatable(&row).is_none(),
            "a saved plan cannot use a default target or another fork"
        );
    }
    row.update.as_mut().unwrap().argv = original;
    row.update.as_mut().unwrap().elevated = true;
    assert!(updatable(&row).is_none(), "prefix binding never permits elevation");
}

#[test]
fn cmux_next_harness_health_npm_update_hides_unbound_saved_commands_from_all_consumers() {
    use acpmux::harness_health::Settings;
    let root = Scratch::new("cache-read");
    let cache = root.path().join("health.json");
    let prefix = root.path().join("selected");
    let (install, real) = root.install(&prefix);
    let plan = update_plan(&install, Some(&real), Some(&real), root.path()).unwrap();
    let bound = json!({
        "id":"bound", "program":"codex", "path":real, "channel":"npm",
        "package":"@manaflow-ai/codex", "version":"1.0.0", "latest":"2.0.0",
        "outdated":true, "auth":"unknown", "checkedAt":1, "update":plan
    });
    let mut old = bound.clone();
    old["id"] = json!("legacy");
    old["update"]["argv"] = json!(["npm", "install", "-g", "@manaflow-ai/codex@latest"]);
    let mut foreign = bound.clone();
    foreign["id"] = json!("other-package");
    foreign["package"] = json!("@openai/codex");
    let mut elevated = bound.clone();
    elevated["id"] = json!("elevated");
    elevated["update"]["elevated"] = json!(true);
    std::fs::write(&cache, json!([old, foreign, bound, elevated]).to_string()).unwrap();
    let service = HealthService::new();
    service.attach(Settings {
        cache: Some(cache),
        home: root.path().to_path_buf(),
        ..Settings::default()
    });
    let rows = service.rows();
    assert_eq!(rows.len(), 4);
    for row in &rows[..2] {
        assert!(row.update.is_none(), "{} exposes a stale command to a health consumer", row.id);
        assert_eq!(row.version.as_deref(), Some("1.0.0"), "observations remain cached");
    }
    assert!(rows[2].update.is_some(), "a bound saved plan remains available");
    assert!(rows[3].update.is_some(), "a bound elevated plan remains available for display");
    assert!(acpmux::harness_health::auto::updatable(&rows[3]).is_none(), "elevation stays refused");
    assert!(!prefix.join("updated").exists(), "loading a cache must not run an updater");
}
