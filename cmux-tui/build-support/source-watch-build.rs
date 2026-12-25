//! Emits no `rerun-if-*` directive on purpose. Cargo then fingerprints this root package with its
//! Git-aware source walker, which prunes target/ and still notices newly-created workspace-root files.

use std::hash::{DefaultHasher, Hash as _, Hasher as _};
use std::process::Command;

fn main() {
    // Cargo reruns cmux-build-identity's script when this package changed. A compile cache that
    // replays build scripts does not: it looks at the inputs the script declared, and a file that is
    // new was not there to declare. So the untracked names go into the library that script links.
    let untracked = Command::new("git")
        .args(["ls-files", "--others", "--exclude-standard", "-z", "--", "."])
        .output()
        .ok()
        .filter(|listed| listed.status.success())
        .map(|listed| listed.stdout)
        .unwrap_or_default();
    let mut names = DefaultHasher::new();
    untracked.hash(&mut names);
    println!("cargo:rustc-env=CMUX_TUI_UNTRACKED_NAMES={:016x}", names.finish());
}
