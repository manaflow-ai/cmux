#[test]
fn a_socket_pair_peer_is_this_user() {
    let (a, _b) = std::os::unix::net::UnixStream::pair().unwrap();
    // SAFETY: geteuid has no preconditions.
    let own = unsafe { libc::geteuid() };
    assert_eq!(super::peer_uid(&a).unwrap(), own);
}

#[test]
fn a_file_that_is_not_a_socket_has_no_peer() {
    let file = std::fs::File::open("/dev/null").unwrap();
    assert!(super::peer_uid(&file).is_err());
}
