//! Whether the HID link to a phone can take a report: the decision part of iPhone Use's Bluetooth
//! backend ([`crate::iphone_bluetooth`]), kept here so it is testable without CoreBluetooth.
//!
//! A report reaches the phone only over the interrupt channel (PSM 0x13) of a link whose control
//! channel (PSM 0x11) is open too: iOS ignores input on an interrupt channel without its control
//! channel. Both must belong to the current link: one peer, opened after the latest connect. Every
//! new connect and every disconnect (of any peer, known or not) forgets the channels, so a socket
//! of an earlier link is never written. 2026-12-17 (preview14): a link whose control channel
//! failed to open, and channels kept from a link whose drop never reached this side, both took
//! reports and answered ok while the phone showed nothing.

/// HID control and interrupt channels.
pub const PSM_CONTROL: u16 = 0x11;
pub const PSM_INTERRUPT: u16 = 0x13;

/// Why the link cannot take a report now.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotReady {
    /// No phone is connected (or the link dropped).
    NoLink,
    /// The channel with this PSM is not open on the current link.
    Missing(u16),
    /// The channel with this PSM is held but its socket is closed or failed.
    Dead(u16),
}

impl std::fmt::Display for NotReady {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            NotReady::NoLink => write!(f, "no phone is connected"),
            NotReady::Missing(psm) => write!(f, "the HID channel psm {psm:#04x} is not open"),
            NotReady::Dead(psm) => write!(f, "the HID channel psm {psm:#04x} is closed"),
        }
    }
}

/// One open channel: its socket and what keeps it open (the platform's channel object).
struct Channel<H> {
    fd: i32,
    held: H,
}

/// The current link: which peer, its generation (one per connect or disconnect), and its open
/// channels. `P` names a peer, `H` is what the platform holds per channel.
pub struct Link<P, H> {
    generation: u64,
    peer: Option<P>,
    control: Option<Channel<H>>,
    interrupt: Option<Channel<H>>,
    /// PSMs asked for on this link and not yet answered, oldest first.
    pending: Vec<u16>,
}

impl<P, H> Default for Link<P, H> {
    fn default() -> Self {
        Link { generation: 0, peer: None, control: None, interrupt: None, pending: Vec::new() }
    }
}

impl<P: PartialEq, H> Link<P, H> {
    /// The current link's generation: a channel open scheduled for an older one is skipped.
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Whether a phone is connected and holds this link.
    pub fn has_peer(&self) -> bool {
        self.peer.is_some()
    }

    /// Starts a new generation for `peer`, forgetting every channel. Answers the dropped holds,
    /// to be released outside the caller's lock.
    fn renew(&mut self, peer: Option<P>) -> Vec<H> {
        self.generation += 1;
        self.peer = peer;
        self.pending.clear();
        [self.control.take(), self.interrupt.take()].into_iter().flatten().map(|c| c.held).collect()
    }

    /// A phone connected: a new link, with no channel open yet.
    pub fn peer_connected(&mut self, peer: P) -> Vec<H> {
        self.renew(Some(peer))
    }

    /// A phone disconnected, whichever it was (bluetoothd may not say): no link.
    pub fn peer_disconnected(&mut self) -> Vec<H> {
        self.renew(None)
    }

    /// This side asked for the channel `psm` on the current link.
    pub fn open_requested(&mut self, psm: u16) {
        self.pending.push(psm);
    }

    /// `peer` opened the channel `psm`. A channel of another peer than the current one starts a
    /// new link for that peer (a phone that connected on its own). Answers whether it was taken
    /// and the holds it replaced; an unknown PSM or a bad socket is not taken.
    pub fn channel_opened(&mut self, peer: P, psm: u16, fd: i32, held: H) -> (bool, Vec<H>) {
        let mut dropped = Vec::new();
        if self.peer.as_ref() != Some(&peer) {
            dropped = self.renew(Some(peer));
        }
        self.pending.retain(|pending| *pending != psm);
        let slot = match psm {
            PSM_CONTROL => &mut self.control,
            PSM_INTERRUPT => &mut self.interrupt,
            _ => {
                dropped.push(held);
                return (false, dropped);
            }
        };
        if fd < 0 {
            dropped.extend(slot.take().map(|c| c.held));
            dropped.push(held);
            return (false, dropped);
        }
        dropped.extend(slot.replace(Channel { fd, held }).map(|c| c.held));
        (true, dropped)
    }

    /// A channel failed to open. `psm` is the channel's when the platform said; otherwise the
    /// oldest one asked for. The channel is not open on this link either way. Answers the PSM it
    /// failed for (None: unknown) and the hold it dropped.
    pub fn channel_failed(&mut self, psm: Option<u16>) -> (Option<u16>, Vec<H>) {
        let psm = match psm {
            Some(psm) => {
                self.pending.retain(|pending| *pending != psm);
                Some(psm)
            }
            None if self.pending.is_empty() => None,
            None => Some(self.pending.remove(0)),
        };
        let dropped = match psm {
            Some(PSM_CONTROL) => self.control.take().map(|c| c.held),
            Some(PSM_INTERRUPT) => self.interrupt.take().map(|c| c.held),
            _ => None,
        };
        (psm, dropped.into_iter().collect())
    }

    /// A channel closed: forgets the held one `is` picks. Answers its PSM and hold.
    pub fn channel_closed(&mut self, is: impl Fn(&H) -> bool) -> Option<(u16, H)> {
        if self.control.as_ref().is_some_and(|c| is(&c.held)) {
            return self.control.take().map(|c| (PSM_CONTROL, c.held));
        }
        if self.interrupt.as_ref().is_some_and(|c| is(&c.held)) {
            return self.interrupt.take().map(|c| (PSM_INTERRUPT, c.held));
        }
        None
    }

    /// The interrupt socket to write a report to, when the current link has both channels open
    /// and `alive` says both sockets are.
    pub fn ready(&self, alive: impl Fn(i32) -> bool) -> Result<i32, NotReady> {
        if self.peer.is_none() {
            return Err(NotReady::NoLink);
        }
        let control = self.control.as_ref().ok_or(NotReady::Missing(PSM_CONTROL))?;
        let interrupt = self.interrupt.as_ref().ok_or(NotReady::Missing(PSM_INTERRUPT))?;
        if !alive(control.fd) {
            return Err(NotReady::Dead(PSM_CONTROL));
        }
        if !alive(interrupt.fd) {
            return Err(NotReady::Dead(PSM_INTERRUPT));
        }
        Ok(interrupt.fd)
    }
}
