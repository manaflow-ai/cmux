use super::volume::{CommandSpec, DEFAULT_CAP_GIB, HOST_FREE_FLOOR_GIB, cap_gib, create_spec};
use std::path::Path;

#[test]
fn cap_is_at_least_the_minimum_and_keeps_the_host_floor() {
    assert_eq!(cap_gib(8, 256), None);
    assert_eq!(cap_gib(20, 256), Some(20));
    assert_eq!(cap_gib(128, 256), Some(64));
    assert_eq!(HOST_FREE_FLOOR_GIB, 40);
}

#[test]
fn create_spec_uses_a_sparse_bundle_at_the_registered_location() {
    let spec = create_spec(Path::new("/home/alice"), 32);
    assert_eq!(spec.program, "hdiutil");
    assert_eq!(
        spec.args,
        vec![
            "create",
            "-type",
            "SPARSEBUNDLE",
            "-fs",
            "APFS",
            "-size",
            "32g",
            "-volname",
            "cmux-worktrees",
            "/home/alice/.cmux/worktrees.sparsebundle",
        ]
    );
    assert_eq!(DEFAULT_CAP_GIB, 64);
}

#[test]
fn command_spec_keeps_argument_boundaries() {
    let spec = CommandSpec::new("hdiutil", ["attach", "/tmp/a path"]);
    assert_eq!(spec.args, vec!["attach", "/tmp/a path"]);
}
