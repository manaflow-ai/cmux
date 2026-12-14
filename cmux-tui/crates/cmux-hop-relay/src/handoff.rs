//! Zero-downtime PoP upgrade (RFD 0142 M3): the running PoP hands its UDP
//! sockets and each allocation's leg state to its successor over a Unix
//! socket, the sockets as `SCM_RIGHTS` descriptors and the state as JSON.
//!
//! Off by default: a PoP listens for a successor only when
//! [`PopConfig::handoff_socket`](crate::server::PopConfig::handoff_socket) is
//! set, and a successor takes over only through
//! [`Pop::take_over`](crate::server::Pop::take_over).
//!
//! ```text
//! successor --connect--> PATH (old PoP: stops reading, unlinks PATH)
//! old --frame{version, allocations: N} + control socket fd--> successor
//! old --frame{allocation state} + relayed socket fd--> successor   (N times)
//! old exits; successor reads both sockets from where the old one stopped
//! ```
//!
//! The sockets never close, so a datagram that arrives mid-handoff waits in
//! the kernel's receive buffer and the successor reads it: nothing is lost
//! unless the handoff outlasts that buffer.
//!
//! A frame is a 4-byte big-endian length (the descriptor rides with its first
//! byte) and that many bytes of JSON.

use std::io::{self, Read};
use std::net::SocketAddr;
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::net::UnixStream;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use cmux_unix_socket::descriptor;
use serde_json::{Value, json};

use crate::leg::LegResume;

pub const VERSION: u64 = 1;
/// A frame's JSON is far smaller; this only bounds a corrupt length.
const MAX_FRAME: u32 = 1 << 20;

/// One allocation as it travels: what the successor needs to go on serving it.
#[derive(Debug, Clone, PartialEq)]
pub struct AllocationState {
    pub session: Vec<u8>,
    pub generation: u64,
    pub phone: SocketAddr,
    pub mac: Option<SocketAddr>,
    /// The relayed address BIND_OK reported (the public IP).
    pub relayed: SocketAddr,
    pub phone_leg: LegResume,
    pub mac_leg: Option<LegResume>,
}

fn invalid(what: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, format!("handoff: {what}"))
}

pub fn resume_json(r: &LegResume) -> Value {
    json!({"next_seq": r.next_seq, "highest": r.highest, "srtt": r.srtt, "clock_ms": r.clock_ms})
}

pub fn resume_from(v: &Value) -> Option<LegResume> {
    Some(LegResume {
        next_seq: u32::try_from(v.get("next_seq")?.as_u64()?).ok()?,
        highest: match v.get("highest")? {
            Value::Null => None,
            h => Some(u32::try_from(h.as_u64()?).ok()?),
        },
        srtt: v.get("srtt").and_then(Value::as_f64),
        clock_ms: u32::try_from(v.get("clock_ms")?.as_u64()?).ok()?,
    })
}

impl AllocationState {
    pub fn to_json(&self) -> Value {
        json!({
            "session": STANDARD.encode(&self.session),
            "generation": self.generation,
            "phone": self.phone.to_string(),
            "mac": self.mac.map(|m| m.to_string()),
            "relayed": self.relayed.to_string(),
            "phone_leg": resume_json(&self.phone_leg),
            "mac_leg": self.mac_leg.as_ref().map(resume_json),
        })
    }

    pub fn from_json(v: &Value) -> io::Result<Self> {
        let addr = |key: &str| -> io::Result<SocketAddr> {
            v.get(key)
                .and_then(Value::as_str)
                .and_then(|s| s.parse().ok())
                .ok_or_else(|| invalid(key))
        };
        let session = v
            .get("session")
            .and_then(Value::as_str)
            .and_then(|s| STANDARD.decode(s).ok())
            .ok_or_else(|| invalid("session"))?;
        let mac = match v.get("mac") {
            None | Some(Value::Null) => None,
            Some(_) => Some(addr("mac")?),
        };
        let mac_leg = match v.get("mac_leg") {
            None | Some(Value::Null) => None,
            Some(m) => Some(resume_from(m).ok_or_else(|| invalid("mac_leg"))?),
        };
        Ok(Self {
            session,
            generation: v
                .get("generation")
                .and_then(Value::as_u64)
                .ok_or_else(|| invalid("generation"))?,
            phone: addr("phone")?,
            mac,
            relayed: addr("relayed")?,
            phone_leg: v
                .get("phone_leg")
                .and_then(resume_from)
                .ok_or_else(|| invalid("phone_leg"))?,
            mac_leg,
        })
    }
}

/// Sends one frame: `body` with `fd` attached.
pub fn send_frame(stream: &UnixStream, body: &Value, fd: &impl AsRawFd) -> io::Result<()> {
    let body = body.to_string().into_bytes();
    let len = u32::try_from(body.len()).ok().filter(|&l| l <= MAX_FRAME);
    let len = len.ok_or_else(|| invalid("frame too large"))?;
    descriptor::send(stream, &len.to_be_bytes(), fd.as_raw_fd())?;
    let mut writer = stream;
    io::Write::write_all(&mut writer, &body)
}

/// Receives one frame and the descriptor that came with it.
pub fn receive_frame(stream: &UnixStream) -> io::Result<(Value, OwnedFd)> {
    let (prefix, fd) = descriptor::receive(stream, 4)?;
    let fd = fd.ok_or_else(|| invalid("frame without a descriptor"))?;
    let prefix: [u8; 4] = prefix.try_into().map_err(|_| invalid("short frame length"))?;
    let len = u32::from_be_bytes(prefix);
    if len > MAX_FRAME {
        return Err(invalid("frame too large"));
    }
    let mut body = vec![0_u8; len as usize];
    let mut reader = stream;
    reader.read_exact(&mut body)?;
    let body = serde_json::from_slice(&body).map_err(|_| invalid("frame is not JSON"))?;
    Ok((body, fd))
}

/// The header frame's JSON.
pub fn header(allocations: usize) -> Value {
    json!({"version": VERSION, "allocations": allocations})
}

/// The allocation count a header announces, if it is a version this build reads.
pub fn read_header(v: &Value) -> io::Result<usize> {
    if v.get("version").and_then(Value::as_u64) != Some(VERSION) {
        return Err(invalid("unknown version"));
    }
    v.get("allocations")
        .and_then(Value::as_u64)
        .and_then(|n| usize::try_from(n).ok())
        .ok_or_else(|| invalid("allocations"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allocation_state_round_trips() {
        let mut phone_leg =
            LegResume { next_seq: u32::MAX, highest: Some(12), ..Default::default() };
        phone_leg.srtt = Some(31.5);
        phone_leg.clock_ms = 9;
        let state = AllocationState {
            session: b"s-1".to_vec(),
            generation: 7,
            phone: "10.0.0.1:4000".parse().unwrap(),
            mac: Some("10.0.0.2:51820".parse().unwrap()),
            relayed: "203.0.113.9:40001".parse().unwrap(),
            phone_leg,
            mac_leg: Some(LegResume { next_seq: 3, ..Default::default() }),
        };
        assert_eq!(AllocationState::from_json(&state.to_json()).unwrap(), state);
        let plain = AllocationState { mac: None, mac_leg: None, ..state };
        assert_eq!(AllocationState::from_json(&plain.to_json()).unwrap(), plain);
    }

    #[test]
    fn a_frame_carries_its_descriptor() {
        let (a, b) = UnixStream::pair().unwrap();
        let udp = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let want = udp.local_addr().unwrap();
        send_frame(&a, &header(2), &udp).unwrap();
        let (body, fd) = receive_frame(&b).unwrap();
        assert_eq!(read_header(&body).unwrap(), 2);
        assert_eq!(std::net::UdpSocket::from(fd).local_addr().unwrap(), want);
    }
}
