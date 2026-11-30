use super::*;

use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

/// A fake upstream: answers each request with its method, path, the route header and the body,
/// as two chunks so the reply streams.
async fn upstream() -> (String, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move {
        loop {
            let (stream, _) = listener.accept().await.unwrap();
            tokio::spawn(async move {
                let io = hyper_util::rt::TokioIo::new(stream);
                let service = hyper::service::service_fn(|request: Request<Incoming>| async move {
                    let route = request
                        .headers()
                        .get(crate::joined_model_plane::HEADER)
                        .map(|v| v.to_str().unwrap().to_owned())
                        .unwrap_or_default();
                    let host = request
                        .headers()
                        .get("host")
                        .map(|v| v.to_str().unwrap().to_owned())
                        .unwrap_or_default();
                    let head = format!(
                        "{} {} route={route} host={host} body=",
                        request.method(),
                        request.uri()
                    );
                    let body = request.into_body().collect().await.unwrap().to_bytes();
                    let chunks: Vec<Result<Frame<Bytes>, Infallible>> =
                        vec![Ok(Frame::data(Bytes::from(head))), Ok(Frame::data(body))];
                    Ok::<_, Infallible>(Response::new(StreamBody::new(futures::stream::iter(
                        chunks,
                    ))))
                });
                let _ =
                    hyper::server::conn::http1::Builder::new().serve_connection(io, service).await;
            });
        }
    });
    (origin, task)
}

async fn forwarder(origin: String) -> u16 {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(serve_for_tests(listener, origin));
    port
}

/// One raw HTTP/1.1 request; the status line and the whole reply.
async fn raw(port: u16, request: &str) -> String {
    let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut out = Vec::new();
    tokio::time::timeout(Duration::from_secs(10), stream.read_to_end(&mut out))
        .await
        .unwrap()
        .unwrap();
    String::from_utf8_lossy(&out).into_owned()
}

#[tokio::test]
async fn a_model_call_goes_to_the_hub_origin_with_the_routes_placeholder_header() {
    let (origin, _up) = upstream().await;
    let port = forwarder(origin.clone()).await;
    let reply = raw(
        port,
        "POST /v1/messages?beta=true HTTP/1.1\r\nhost: evil.example\r\nx-cmux-inference-authorization: Bearer agent-made-up\r\ncontent-length: 5\r\nconnection: close\r\n\r\nhello",
    )
    .await;
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    let ours = crate::joined_model_plane::header_value();
    let upstream_host = origin.trim_start_matches("http://");
    // The upstream answers in two chunks (head, then the body it read), so the body follows a
    // chunk-size line: the stream is carried chunk by chunk, not buffered whole.
    let head = format!("POST /v1/messages?beta=true route={ours} host={upstream_host} body=");
    let at = reply.find(&head);
    assert!(
        at.is_some(),
        "the agent's Host and header never reach the hub; the placeholder does: {reply}"
    );
    assert!(reply[at.unwrap() + head.len()..].contains("\r\nhello\r\n"), "body carried: {reply}");
    assert!(!reply.contains("agent-made-up"), "{reply}");
}

#[tokio::test]
async fn only_model_paths_and_origin_form_requests_are_carried() {
    let (origin, _up) = upstream().await;
    let port = forwarder(origin).await;
    for (request, status) in [
        ("GET /v1/models HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n", "200"),
        ("GET /v1/models/claude HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n", "200"),
        ("GET /v1/messagesX HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n", "404"),
        ("GET /api/sessions HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n", "404"),
        ("GET /v1/messages/../../admin HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n", "404"),
        ("GET /v1/messages/%2e%2e/admin HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n", "404"),
        ("GET /v1/messages//x HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n", "404"),
        ("DELETE /v1/messages HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n", "405"),
        (
            "GET http://127.0.0.1:1/v1/messages HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n",
            "400",
        ),
        ("CONNECT 127.0.0.1:22 HTTP/1.1\r\nhost: 127.0.0.1:22\r\nconnection: close\r\n\r\n", "400"),
    ] {
        let reply = raw(port, request).await;
        assert!(reply.starts_with(&format!("HTTP/1.1 {status}")), "{request:?} -> {reply}");
    }
}

#[tokio::test]
async fn no_join_answers_503_and_dials_nothing() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(serve_with(listener, Arc::new(|| None)));
    let reply = raw(
        port,
        "POST /v1/messages HTTP/1.1\r\nhost: x\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
    )
    .await;
    assert!(reply.starts_with("HTTP/1.1 503"), "{reply}");
}

#[tokio::test]
async fn the_destination_is_read_again_for_every_request() {
    let (first, _a) = upstream().await;
    let (second, _b) = upstream().await;
    let now = Arc::new(Mutex::new(None::<String>));
    let client =
        cmux_egress::client_builder("acpmux::joined_forward_tests").no_proxy().build().unwrap();
    let read = now.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(serve_with(
        listener,
        Arc::new(move || {
            read.lock().unwrap().clone().map(|origin| Upstream { origin, client: client.clone() })
        }),
    ));
    let call = "GET /v1/models HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n";
    assert!(raw(port, call).await.starts_with("HTTP/1.1 503"));
    *now.lock().unwrap() = Some(first.clone());
    assert!(
        raw(port, call).await.contains(&format!("host={}", first.trim_start_matches("http://")))
    );
    *now.lock().unwrap() = Some(second.clone());
    assert!(
        raw(port, call).await.contains(&format!("host={}", second.trim_start_matches("http://")))
    );
}
