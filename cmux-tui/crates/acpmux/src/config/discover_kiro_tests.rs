use super::*;

fn on_path(names: &'static [&'static str]) -> impl Fn(&str) -> Option<String> {
    move |name| names.contains(&name).then(|| format!("/opt/bin/{name}"))
}

/// Kiro CLI (`kiro-cli`) speaks ACP itself (`kiro-cli acp`). On PATH it is
/// discovered as the `kiro` harness so cmux NEXT can list, probe and run it
/// without needing a cached ACP Registry entry.
#[test]
fn kiro_cli_on_path_runs_kiro_cli_acp() {
    let found = discover_harnesses_from(None, &on_path(&["kiro-cli"]));
    let kiro = found.get("kiro").expect("kiro-cli on PATH is a harness");
    assert_eq!(kiro.kind, HarnessKind::Acp);
    assert_eq!(kiro.argv, ["/opt/bin/kiro-cli", "acp"]);
    assert_eq!(crate::config::derive_family("kiro", kiro), "kiro");
    assert!(discoverable("kiro"));
}

/// A `kiro` the person imported from ~/.acpx stays theirs.
#[test]
fn kiro_imported_from_acpx_stays_theirs() {
    let acpx = r#"{"agents": {"kiro": {"argv": ["/Users/me/bin/my-kiro", "acp"]}}}"#;
    let found = discover_harnesses_from(Some(acpx), &on_path(&["kiro-cli"]));
    assert_eq!(found["kiro"].argv, ["/Users/me/bin/my-kiro", "acp"]);
}
