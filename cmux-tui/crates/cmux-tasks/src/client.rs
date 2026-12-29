//! Reaching the owner: the socket of a running `cmux-tasks serve`, or the
//! store in-process under its writer lock when no server runs. Either way
//! there is exactly one writer.

use std::io::{self, BufRead, BufReader, Write};

use cmux_tasks_core::Origin;
use cmux_tasks_core::ids::Principal;
use serde::Serialize;
use serde_json::Value;

use crate::engine::{Engine, system_clock};
use crate::owner::LocalOwner;
use crate::protocol::{ErrorBody, ErrorCode, Request, ServerLine};
#[cfg(unix)]
use crate::protocol::{HelloLineRef, HelloRef, RequestRef};
use crate::store::OpenError;

/// Longest wait for one request's reply.
const CALL_DEADLINE: std::time::Duration = std::time::Duration::from_secs(30);

pub enum Conn {
    #[cfg(unix)]
    Socket {
        reader: BufReader<std::os::unix::net::UnixStream>,
        writer: std::os::unix::net::UnixStream,
        next_id: u64,
    },
    InProcess {
        engine: Box<Engine>,
        actor: Principal,
    },
}

#[cfg(unix)]
impl Conn {
    /// A connection on an already open owner socket, sending no hello (the
    /// owner stamps it as the machine's person): reads and writes share the
    /// one socket, so a read timeout set on `stream` bounds every reply.
    pub fn from_socket(stream: std::os::unix::net::UnixStream) -> io::Result<Self> {
        Ok(Conn::Socket { reader: BufReader::new(stream.try_clone()?), writer: stream, next_id: 0 })
    }
}

fn unreachable(message: impl Into<String>) -> ErrorBody {
    ErrorBody::new(ErrorCode::OwnerUnreachable, message)
}

impl Conn {
    /// Connect to the local owner: socket first, else open the store.
    pub fn open(
        owner: &LocalOwner,
        actor: &Principal,
        key_prefix: &str,
    ) -> Result<Self, ErrorBody> {
        #[cfg(unix)]
        if let Ok(stream) = std::os::unix::net::UnixStream::connect(&owner.socket) {
            let writer = stream.try_clone().map_err(|e| unreachable(e.to_string()))?;
            let mut conn = Conn::Socket { reader: BufReader::new(stream), writer, next_id: 0 };
            conn.send_serializable(&HelloLineRef { hello: HelloRef { actor } })
                .map_err(|e| unreachable(e.to_string()))?;
            return Ok(conn);
        }
        match Engine::open(&owner.dir, &owner.team, key_prefix, system_clock()) {
            Ok(engine) => Ok(Conn::InProcess { engine: Box::new(engine), actor: actor.clone() }),
            Err(OpenError::Locked) => {
                Err(unreachable("the Tasks owner holds the store but its socket is not answering"))
            }
            Err(e) => Err(ErrorBody::new(ErrorCode::Internal, e.to_string())),
        }
    }

    /// Bound every later read on the socket (bounded `task watch`).
    pub fn set_deadline(&mut self, after: std::time::Duration) {
        #[cfg(unix)]
        if let Conn::Socket { reader, .. } = self {
            let _ = reader.get_ref().set_read_timeout(Some(after));
        }
        #[cfg(not(unix))]
        let _ = after;
    }

    /// Wait without a deadline (unbounded `task watch`).
    pub fn clear_deadline(&mut self) {
        #[cfg(unix)]
        if let Conn::Socket { reader, .. } = self {
            let _ = reader.get_ref().set_read_timeout(None);
        }
    }

    pub fn is_in_process(&self) -> bool {
        matches!(self, Conn::InProcess { .. })
    }

    #[cfg(unix)]
    fn send_serializable<T: Serialize>(&mut self, value: &T) -> io::Result<()> {
        if let Conn::Socket { writer, .. } = self {
            let mut text = Vec::with_capacity(256);
            serde_json::to_writer(&mut text, value).map_err(io::Error::other)?;
            text.push(b'\n');
            writer.write_all(&text)?;
        }
        Ok(())
    }

    #[cfg(unix)]
    fn read_line_into(&mut self, buf: &mut String) -> Result<ServerLine, ErrorBody> {
        if let Conn::Socket { reader, .. } = self {
            buf.clear();
            let n = reader.read_line(buf).map_err(|e| match e.kind() {
                io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut => {
                    ErrorBody::new(ErrorCode::Timeout, "deadline passed")
                }
                _ => unreachable(e.to_string()),
            })?;
            if n == 0 {
                return Err(unreachable("the Tasks owner closed the connection"));
            }
            return serde_json::from_str(buf)
                .map_err(|e| ErrorBody::new(ErrorCode::Internal, format!("bad owner line: {e}")));
        }
        Err(ErrorBody::new(ErrorCode::Usage, "no socket connection"))
    }

    /// Next line from the owner (socket mode only).
    pub fn read_line(&mut self) -> Result<ServerLine, ErrorBody> {
        #[cfg(unix)]
        {
            let mut text = String::new();
            self.read_line_into(&mut text)
        }
        #[cfg(not(unix))]
        {
            Err(ErrorBody::new(ErrorCode::Usage, "no socket connection"))
        }
    }

    /// One request; returns the reply and the settled sequence.
    pub fn call(
        &mut self,
        op: &str,
        params: Value,
        key: Option<String>,
    ) -> Result<(Value, u64), ErrorBody> {
        self.call_with_origin(op, params, key, None, CALL_DEADLINE)
    }

    /// One request with an `origin` (a relay that knows the person acted,
    /// such as the daemon's Tasks page link) and the reply `deadline` on a
    /// socket; returns the reply and the settled sequence.
    pub fn call_with_origin(
        &mut self,
        op: &str,
        params: Value,
        key: Option<String>,
        origin: Option<Origin>,
        deadline: std::time::Duration,
    ) -> Result<(Value, u64), ErrorBody> {
        match self {
            Conn::InProcess { engine, actor } => {
                let request = Request { id: 1, op: op.to_owned(), params, key, origin };
                let outcome = engine.handle(actor, request).map_err(|e| {
                    ErrorBody::new(ErrorCode::Internal, format!("log write failed: {e}"))
                })?;
                outcome.reply.map(|v| (v, outcome.settled.seq))
            }
            #[cfg(unix)]
            Conn::Socket { next_id, .. } => {
                *next_id = next_id.saturating_add(1);
                let id = *next_id;
                self.set_deadline(deadline);
                let request = RequestRef { id, op, params: &params, key: key.as_deref(), origin };
                self.send_serializable(&request).map_err(|e| unreachable(e.to_string()))?;
                let mut reply = None;
                let mut buf = String::with_capacity(256);
                loop {
                    match self.read_line_into(&mut buf)? {
                        ServerLine::Ok { id: rid, ok } if rid == id => reply = Some(Ok(ok)),
                        ServerLine::Err { id: rid, err } if rid == id => reply = Some(Err(err)),
                        // A line the owner could not parse has no request id
                        // and no settle line: fail now instead of waiting.
                        ServerLine::Err { id: 0, err } => return Err(err),
                        ServerLine::Settled { settled } if settled.id == id => {
                            let reply = reply.unwrap_or_else(|| {
                                Err(ErrorBody::new(ErrorCode::Internal, "settled without a reply"))
                            });
                            return reply.map(|v| (v, settled.seq));
                        }
                        _ => {}
                    }
                }
            }
        }
    }
}

#[cfg(all(test, unix))]
mod from_socket_tests {
    use super::Conn;
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;

    #[test]
    fn from_socket_sends_a_request_and_reads_its_reply_on_one_socket() {
        let (ours, owner) = UnixStream::pair().unwrap();
        let mut conn = Conn::from_socket(ours).unwrap();
        assert!(!conn.is_in_process());
        let fake_owner = std::thread::spawn(move || {
            let mut lines = BufReader::new(owner.try_clone().unwrap()).lines();
            let request: serde_json::Value =
                serde_json::from_str(&lines.next().unwrap().unwrap()).unwrap();
            assert_eq!(request["op"], "task.get");
            assert_eq!(request["id"], 1);
            let mut owner = owner;
            writeln!(owner, r#"{{"id":1,"ok":{{"hello":true}}}}"#).unwrap();
            writeln!(owner, r#"{{"settled":{{"id":1,"tx":"t","seq":7}}}}"#).unwrap();
        });
        let (reply, seq) = conn.call("task.get", serde_json::json!({}), None).unwrap();
        fake_owner.join().unwrap();
        assert_eq!(reply, serde_json::json!({"hello": true}));
        assert_eq!(seq, 7);
    }
}
