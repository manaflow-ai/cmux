use super::*;

fn on_path(names: &'static [&'static str]) -> impl Fn(&str) -> Option<String> {
    move |name| names.contains(&name).then(|| format!("/opt/bin/{name}"))
}

/// pi speaks ACP only through its adapter: with `pi-acp` on PATH (the
/// Cloud image bakes it beside `pi`), `pi` is an ACP harness that runs it,
/// so a Cloud chat can start pi (hq#11225).
#[test]
fn pi_acp_on_path_makes_pi_an_acp_harness() {
    let found = discover_harnesses_from(None, &on_path(&["pi", "pi-acp"]));
    let pi = found.get("pi").expect("pi-acp on PATH is the pi harness");
    assert_eq!(pi.kind, HarnessKind::Acp);
    assert_eq!(pi.argv, ["/opt/bin/pi-acp"]);
    assert_eq!(crate::config::derive_family("pi", pi), "pi");
}

/// `pi` alone is not a chat harness: without the adapter the catalog has no
/// `pi`, which is why an image that shipped only `pi` refused the start.
#[test]
fn pi_without_the_adapter_is_not_offered() {
    let found = discover_harnesses_from(None, &on_path(&["pi"]));
    assert!(!found.contains_key("pi"));
}

#[test]
fn native_copilot_uses_its_own_login_even_with_opencode_present() {
    let found = discover_harnesses_from(None, &on_path(&["copilot", "opencode"]));
    let id = "github-copilot-cli";
    let cli = found.get(id).expect("native Copilot CLI");
    assert_eq!(cli.argv, ["/opt/bin/copilot", "--acp"]);
    assert_eq!(
        crate::registry::copilot_login_argv(id, &cli.argv).unwrap(),
        ["/opt/bin/copilot", "login"]
    );
    assert_eq!(found.get("github-copilot").unwrap().argv, ["/opt/bin/opencode", "acp"]);
}
