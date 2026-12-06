//! The `cmux.protocol/N` versions this build speaks (RFD 0246 rule 2: a peer is
//! judged by a range, never by equality with this build's one version).
//!
//! An envelope names `cmux.protocol/N`. This build accepts every `N` in
//! `PROTOCOL_MIN_MAJOR..=PROTOCOL_MAJOR`, so the day `PROTOCOL` moves to `/3`
//! a `/2` peer keeps working while `PROTOCOL_MIN_MAJOR` stays at 2, and
//! features that differ between them gate on capabilities, not on `N`.

/// The family every envelope's `protocol` starts with.
pub const PROTOCOL_FAMILY: &str = "cmux.protocol/";
/// The oldest major this build still speaks. `cmux.protocol/1` is refused.
pub const PROTOCOL_MIN_MAJOR: u32 = 2;
/// The newest major this build speaks: the one in [`super::PROTOCOL`].
pub const PROTOCOL_MAJOR: u32 = 2;

const _: () = assert!(PROTOCOL_MIN_MAJOR <= PROTOCOL_MAJOR);

/// A peer's `protocol` outside the window, typed so a caller can tell
/// which side is behind.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProtocolIncompatible {
    /// Not `cmux.protocol/<number>` at all.
    Unrecognized(String),
    /// Older than the window.
    TooOld { peer: u32, min: u32 },
    /// Newer than the window.
    TooNew { peer: u32, max: u32 },
}

impl std::fmt::Display for ProtocolIncompatible {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unrecognized(text) => write!(f, "protocol {text:?} is not {PROTOCOL_FAMILY}N"),
            Self::TooOld { peer, min } => {
                write!(
                    f,
                    "{PROTOCOL_FAMILY}{peer} is older than {PROTOCOL_FAMILY}{min}, the oldest this build speaks"
                )
            }
            Self::TooNew { peer, max } => {
                write!(
                    f,
                    "{PROTOCOL_FAMILY}{peer} is newer than {PROTOCOL_FAMILY}{max}, the newest this build speaks"
                )
            }
        }
    }
}

/// An inclusive `cmux.protocol/N` range.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProtocolWindow {
    pub min: u32,
    pub max: u32,
}

impl ProtocolWindow {
    /// This build's window.
    pub const OURS: ProtocolWindow =
        ProtocolWindow { min: PROTOCOL_MIN_MAJOR, max: PROTOCOL_MAJOR };

    /// The major of `protocol` when this window speaks it.
    pub fn accept(self, protocol: &str) -> Result<u32, ProtocolIncompatible> {
        let major = protocol
            .strip_prefix(PROTOCOL_FAMILY)
            .filter(|digits| !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()))
            .and_then(|digits| digits.parse::<u32>().ok())
            .ok_or_else(|| ProtocolIncompatible::Unrecognized(protocol.to_string()))?;
        if major < self.min {
            Err(ProtocolIncompatible::TooOld { peer: major, min: self.min })
        } else if major > self.max {
            Err(ProtocolIncompatible::TooNew { peer: major, max: self.max })
        } else {
            Ok(major)
        }
    }

    pub fn accepts(self, protocol: &str) -> bool {
        self.accept(protocol).is_ok()
    }
}

/// Whether this build speaks the peer's `protocol` (its window, not equality).
pub fn protocol_accepted(protocol: &str) -> bool {
    ProtocolWindow::OURS.accepts(protocol)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ours_holds_this_builds_protocol() {
        assert_eq!(ProtocolWindow::OURS.accept(super::super::PROTOCOL), Ok(PROTOCOL_MAJOR));
        assert_eq!(super::super::PROTOCOL, format!("{PROTOCOL_FAMILY}{PROTOCOL_MAJOR}"));
    }

    #[test]
    fn an_old_peer_inside_the_window_is_accepted() {
        // The build after a bump to /3: its window is 2..=3, and today's /2 peer still talks.
        let next = ProtocolWindow { min: PROTOCOL_MIN_MAJOR, max: PROTOCOL_MAJOR + 1 };
        assert_eq!(next.accept(super::super::PROTOCOL), Ok(PROTOCOL_MAJOR));
        assert_eq!(
            next.accept(&format!("{PROTOCOL_FAMILY}{}", PROTOCOL_MAJOR + 1)),
            Ok(PROTOCOL_MAJOR + 1)
        );
    }

    #[test]
    fn outside_the_window_is_typed() {
        assert_eq!(
            ProtocolWindow::OURS.accept("cmux.protocol/1"),
            Err(ProtocolIncompatible::TooOld { peer: 1, min: PROTOCOL_MIN_MAJOR })
        );
        assert_eq!(
            ProtocolWindow::OURS.accept(&format!("{PROTOCOL_FAMILY}{}", PROTOCOL_MAJOR + 1)),
            Err(ProtocolIncompatible::TooNew { peer: PROTOCOL_MAJOR + 1, max: PROTOCOL_MAJOR })
        );
        for bad in ["cmux.protocol/", "cmux.protocol/2a", "cmux.protocol/+2", "cmux.pane/0", ""] {
            assert!(matches!(
                ProtocolWindow::OURS.accept(bad),
                Err(ProtocolIncompatible::Unrecognized(_))
            ));
        }
    }
}
