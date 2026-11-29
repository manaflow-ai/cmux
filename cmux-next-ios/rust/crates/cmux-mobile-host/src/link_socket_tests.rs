use super::*;

#[test]
fn the_link_socket_sits_beside_the_daemon_socket() {
    check_socket_path("/tmp/cmux-tui-501/main.sock", "/tmp/cmux-tui-501/main.link.sock").unwrap();
    check_socket_path("/tmp/cmux-tui-501/cmux-next-dev.sock", "/tmp/cmux-tui-501/cmux-next-dev.link.sock")
        .unwrap();
}

#[test]
fn peer_close_codes_map_to_our_answers() {
    assert_eq!(close_code("denied"), "denied");
    assert_eq!(close_code("not_granted"), "refused");
}
