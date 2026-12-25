use super::super::{Channel, detect, update_plan};
use std::path::{Path, PathBuf};

fn home() -> PathBuf {
    PathBuf::from("/Users/someone")
}

/// The channel and update plan cmux reads for a real file at `real`, launched as `program`.
fn read(program: &str, real: &Path) -> (Channel, Option<Vec<String>>) {
    let install = detect(program, Some(real), &home());
    let plan = update_plan(&install, Some(real), Some(real), &home()).map(|p| p.argv);
    (install.channel, plan)
}

#[test]
fn nix_store_harness_gets_no_npm_update_plan() {
    // nixpkgs' claude-code is a buildNpmPackage: its file sits under the store's node_modules.
    let real = Path::new(
        "/nix/store/0abc-claude-code-1.0.0/lib/node_modules/@anthropic-ai/claude-code/cli.js",
    );
    assert_eq!(read("claude", real), (Channel::Standalone, None));
}

#[test]
fn mise_npm_backend_harness_gets_no_npm_update_plan() {
    let real = home().join(
        ".local/share/mise/installs/npm-openai-codex/0.50.0/lib/node_modules/@openai/codex/bin/codex.js",
    );
    assert_eq!(read("codex", &real), (Channel::Standalone, None));
}

#[test]
fn volta_package_image_harness_gets_no_npm_update_plan() {
    let real = home().join(
        ".volta/tools/image/packages/@openai/codex/lib/node_modules/@openai/codex/bin/codex.js",
    );
    assert_eq!(read("codex", &real), (Channel::Standalone, None));
}

#[test]
fn npm_global_under_mise_node_still_updates_with_npm() {
    let prefix = home().join(".local/share/mise/installs/node/22.11.0");
    let real = prefix.join("lib/node_modules/@openai/codex/bin/codex.js");
    let (channel, plan) = read("codex", &real);
    assert_eq!(channel, Channel::Npm);
    let plan = plan.expect("an npm global under mise's Node keeps its npm updater");
    assert_eq!(plan[..5], ["npm", "install", "-g", "--prefix", prefix.to_str().unwrap()]);
    assert_eq!(plan[5], "@openai/codex@latest");
}

#[test]
fn plain_npm_global_still_updates_with_npm() {
    let real = Path::new("/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js");
    let (channel, plan) = read("codex", real);
    assert_eq!(channel, Channel::Npm);
    assert_eq!(plan.unwrap()[4], "/opt/homebrew");
}
