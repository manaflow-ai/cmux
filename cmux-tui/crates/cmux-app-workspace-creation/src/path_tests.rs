use super::*;

#[test]
fn tilde_expands_only_the_persons_home() {
    assert_eq!(expand_tilde("~", "/Users/a"), "/Users/a");
    assert_eq!(expand_tilde("~/", "/Users/a"), "/Users/a");
    assert_eq!(expand_tilde("~/src/x", "/Users/a/"), "/Users/a/src/x");
    assert_eq!(expand_tilde("~/src/x/", "/Users/a"), "/Users/a/src/x");
    assert_eq!(expand_tilde("~bob/x", "/Users/a"), "~bob/x");
    assert_eq!(expand_tilde("/tmp/~", "/Users/a"), "/tmp/~");
    assert_eq!(expand_tilde("", "/Users/a"), "");
    assert_eq!(expand_tilde("~", "/"), "/");
}

#[test]
fn folder_name_is_the_standardized_last_component() {
    assert_eq!(folder_name("/Users/a/proj", None).as_deref(), Some("proj"));
    assert_eq!(folder_name("/Users/a/proj/", None).as_deref(), Some("proj"));
    assert_eq!(folder_name("/Users/a/proj/./", None).as_deref(), Some("proj"));
    assert_eq!(folder_name("/Users/a/proj/sub/..", None).as_deref(), Some("proj"));
    assert_eq!(folder_name("/Users/a/  spaced  ", None).as_deref(), Some("spaced"));
    assert_eq!(folder_name("/", None), None);
    assert_eq!(folder_name("/..", None), None);
    assert_eq!(folder_name("/a/   ", None), None);
    assert_eq!(folder_name("proj", Some("/work")).as_deref(), Some("proj"));
    assert_eq!(folder_name("..", Some("/work/x")).as_deref(), Some("work"));
}
