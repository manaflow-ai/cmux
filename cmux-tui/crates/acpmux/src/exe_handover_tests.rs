use super::*;

#[test]
fn a_binary_renamed_over_or_removed_reads_replaced_and_an_untouched_one_does_not() {
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("acpmux");
    std::fs::write(&exe, b"build one").unwrap();
    let watch = ExeWatch::new(exe.clone());
    assert!(!watch.replaced(), "an untouched binary read as replaced");
    let staged = dir.path().join("acpmux.new");
    std::fs::write(&staged, b"build two").unwrap();
    std::fs::rename(&staged, &exe).unwrap();
    assert!(watch.replaced(), "a binary renamed over the old one was not seen");
    let again = ExeWatch::new(exe.clone());
    std::fs::remove_file(&exe).unwrap();
    assert!(again.replaced(), "a removed binary was not seen");
}

#[test]
fn no_listener_is_taken_for_another_socket_or_none_handed() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("a.sock");
    assert!(inherited_listener(&socket).is_none());
}
