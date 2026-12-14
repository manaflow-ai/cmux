use super::*;

/// The first lines of a real `agy acp` log (agy 1.5.27).
const LOG: &str = "I1209 23:45:39.975952       1 serve.go:30] Starting ACP server (pid 5328, worker=false, isJetski=false)\n\
I1209 23:45:40.012945      20 server.go:1478] Language server listening on random port at 60092 for HTTPS (gRPC)\n\
I1209 23:45:40.013460      20 server.go:1486] Language server listening on random port at 60093 for HTTP\n";

#[test]
fn the_http_port_is_the_one_agy_logged_for_http() {
    assert_eq!(port_in_log(LOG), Some(60093));
    assert_eq!(port_in_log("I1209 serve.go:30] Starting ACP server (pid 5328)\n"), None);
}

#[test]
fn the_log_is_the_newest_one_of_that_process() {
    let dir = tempfile::tempdir().unwrap();
    let write = |name: &str, port: u16| {
        let text = format!("x] Language server listening on random port at {port} for HTTP\n");
        std::fs::write(dir.path().join(name), text).unwrap();
    };
    write("acp-server-20261201_100000-5328.log", 1111);
    write("acp-server-20261209_234539-5328.log", 60093);
    write("acp-server-20261209_234539-15328.log", 2222);
    write("cli-20261209_234539.log", 3333);
    assert_eq!(http_port(dir.path(), 5328), Some(60093));
    assert_eq!(http_port(dir.path(), 15328), Some(2222));
    assert_eq!(http_port(dir.path(), 77), None);
}

#[test]
fn only_a_200_status_line_took_it() {
    assert!(answered_ok(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"));
    assert!(!answered_ok(
        b"HTTP/1.0 400 Bad Request\r\n\r\nClient sent an HTTP request to an HTTPS server."
    ));
    assert!(!answered_ok(b"\x15\x03\x01\x00\x02\x02"));
    assert!(!answered_ok(b""));
}

/// A loopback server that answers like agy's language server: the main-only cancel reaches it
/// with the conversation id and `killBackgroundTasks: false`.
#[tokio::test]
async fn the_cancel_names_one_conversation_and_spares_background_work() {
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let served = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut got = Vec::new();
        let mut buf = [0u8; 1024];
        while !String::from_utf8_lossy(&got).contains("killBackgroundTasks") {
            let n = socket.read(&mut buf).await.unwrap();
            if n == 0 {
                break;
            }
            got.extend_from_slice(&buf[..n]);
        }
        socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}").await.unwrap();
        String::from_utf8_lossy(&got).into_owned()
    });
    let dir = tempfile::tempdir().unwrap();
    let log = format!("x] Language server listening on random port at {port} for HTTP\n");
    std::fs::write(dir.path().join("acp-server-20261210_000000-4242.log"), log).unwrap();
    assert_eq!(cancel_one(dir.path().to_path_buf(), 4242, "c-1").await, Ok(port));
    let request = served.await.unwrap();
    assert!(request.starts_with(&format!("POST {CANCEL_ONE} HTTP/1.1\r\n")));
    assert!(request.contains("\"cascadeId\":\"c-1\""));
    assert!(request.contains("\"killBackgroundTasks\":false"));
}
