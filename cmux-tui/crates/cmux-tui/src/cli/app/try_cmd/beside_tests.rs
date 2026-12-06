use super::*;

#[test]
fn only_our_branches_always_go_beside() {
    assert!(always("ours/next"));
    assert!(always("ours/next-wip"));
    assert!(!always("ours/"));
    assert!(!always("feat-cmux-next"));
    assert!(!always("lane/ours/next"));
    assert!(!always("72473"));
}

#[test]
fn a_branch_goes_beside_by_default_a_pr_or_commit_does_not() {
    use super::super::resolve::classify;
    let by = |t: &str| by_default(t, &classify(t).unwrap());
    assert!(by("ours/next"));
    assert!(by("feat-cmux-next"));
    assert!(by("lane/app-try"));
    assert!(!by("72473"));
    assert!(!by("#72473"));
    assert!(!by("b69f56c9ccbb"));
}

#[test]
fn no_build_names_the_way_out() {
    assert!(no_build("ours/next", "abc1234").contains("only beside"));
    assert!(no_build("lane/x", "abc1234").contains("--in-place"));
}

#[test]
fn a_branch_names_its_own_side_instance() {
    assert_eq!(side_name("ours/next"), "ours-next");
    assert_eq!(side_name("ours/next-wip"), "ours-next-wip");
    assert_eq!(side_name("ours//Odd_Name"), "ours-odd-name");
}

#[test]
fn the_copy_is_made_from_the_unpacked_build_with_its_label() {
    let words = make_args("ours-next", Path::new("/s/unpacked/cmux.app"), "cmux ours/next");
    assert_eq!(
        words,
        ["make", "ours-next", "--from", "/s/unpacked/cmux.app", "--label", "cmux ours/next"]
    );
}
