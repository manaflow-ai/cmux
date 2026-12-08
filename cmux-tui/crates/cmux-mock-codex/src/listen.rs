//! `cmux-mock-codex app-server --listen unix://PATH`: one mock server for many chats, as Codex's
//! shared app-server is to acpmux's pool (`acpmux codex-link`, one relay per chat). Each
//! connection on the socket is a WebSocket ([`crate::ws`]) that speaks the same JSON-RPC as
//! stdio, and gets only the turns and items of the threads it started or resumed.
//!
//! This is the mock's only socket: a Unix socket at the path it is told, which it listens on and
//! never connects to. Nothing here reaches a network.

use std::io::{self, BufReader};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};

use serde_json::Value;

use crate::config::Config;
use crate::server::Server;
use crate::ws::{self, Lines, Message};

type Out = Lines<UnixStream>;

/// The longest one line waits on a client that is not reading.
const WRITE_WAIT: std::time::Duration = std::time::Duration::from_secs(10);

/// Listens on `path` and serves every connection until the process is ended (acpmux's keeper
/// ends it with a signal).
pub fn serve(path: &Path, cfg: Config) -> io::Result<()> {
    let listener = UnixListener::bind(path)?;
    let server: Arc<Server<Out>> = Server::shared(cfg);
    for stream in listener.incoming() {
        // A connection that failed before it was accepted: the next one is unaffected.
        let Ok(stream) = stream else { continue };
        let server = Arc::clone(&server);
        let started = std::thread::Builder::new()
            .name("mock-connection".to_owned())
            .spawn(move || connection(&server, stream));
        if let Err(e) = started {
            eprintln!("cmux-mock-codex: could not serve a connection: {e}");
        }
    }
    Ok(())
}

/// One client from its handshake to its close; its threads are unsubscribed when it goes. The
/// thread ends with the connection and holds nothing after it.
fn connection(server: &Arc<Server<Out>>, stream: UnixStream) {
    let Ok(mut writer) = stream.try_clone() else { return };
    // A client that stopped reading must not hold up the turns of the others: a line it does
    // not take in this long is dropped, as a line to a closed stdout is.
    let _ = writer.set_write_timeout(Some(WRITE_WAIT));
    let mut reader = BufReader::new(stream);
    if ws::accept(&mut reader, &mut writer).is_err() {
        return;
    }
    let out = Arc::new(Mutex::new(Lines::new(writer)));
    let conn = server.attach(Arc::clone(&out));
    loop {
        match ws::read(&mut reader) {
            Ok(Message::Text(text)) => {
                if let Ok(msg) = serde_json::from_str::<Value>(&text) {
                    server.handle_from(conn, &msg);
                }
            }
            Ok(Message::Ping(payload)) => {
                let _ = out.lock().unwrap_or_else(PoisonError::into_inner).pong(&payload);
            }
            Ok(Message::Other) => {}
            Ok(Message::Close) | Err(_) => break,
        }
    }
    server.detach(conn);
    // Best effort: the client may be gone already.
    let _ = out.lock().unwrap_or_else(PoisonError::into_inner).close();
}
