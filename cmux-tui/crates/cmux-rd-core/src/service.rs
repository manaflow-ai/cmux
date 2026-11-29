//! Hello service routing and feature negotiation (rd change C1,
//! plans/cmux-next/remote-tab-protocol.md section 7). Every service shares
//! overlay port 4103 and one rd session per peer pair; the host routes a
//! session by the hello `service` and refuses a service it does not serve.
//! A peer uses an optional rd feature only when both sides list it: the
//! viewer offers `caps` in hello, the host answers the intersection in welcome.

/// The service names live in cmux-rd-proto (the wire); re-exported here.
pub use cmux_rd_proto::{SERVICE_DESKTOP, SERVICE_REMOTE_BROWSER};

/// Most caps in one hello.
pub const MAX_CAPS: usize = 32;
/// Longest cap name.
pub const MAX_CAP_LEN: usize = 64;

/// Names of optional rd features (remote-desktop coordination note, C1-C8).
pub mod caps {
    /// The service input event tag 0x80 (C2).
    pub const INPUT_SERVICE: &str = "input.service";
    /// Lossless tile streams (C3).
    pub const TILE: &str = "tile";
    /// Viewer-to-host media (C4).
    pub const UP_MEDIA: &str = "up_media";
    /// Bulk stream frames (C5).
    pub const BULK: &str = "bulk";
    /// Streams other than 0, opened with `stream.open` (C6).
    pub const STREAM_OPEN: &str = "stream.open";
    /// Session clock offset (C8).
    pub const CLOCK: &str = "clock";
    /// A UDP media link (cmux-rd-link) next to a stream carrier: `link_offer`,
    /// `link_answer`, `link_candidate` and `link_state` on the control stream.
    pub const LINK_UDP: &str = "link.udp";
    /// The remote cursor as metadata (cmux-rd-proto `cursor`): the host captures without
    /// the cursor and sends `CursorPos` datagrams and `cursor_shape` control messages; the
    /// viewer draws the cursor itself. A viewer that does not offer it keeps the cursor in
    /// the picture.
    pub const CURSOR: &str = "cursor";
    /// VideoToolbox long-term-reference loss recovery.
    pub const LTR: &str = "video.ltr";
    /// Frames over one FEC block (255 shards) keep their parity, split across interleaved
    /// blocks (cmux-rd-proto `fec_blocks`); the viewer rebuilds each block on its own. A
    /// viewer that does not offer it refuses such headers, so it gets those frames with
    /// only the parity one block holds.
    pub const FEC_BLOCKS: &str = "fec.blocks";
    /// The viewer shows a picture smaller than the stream scaled up to the stream's size and
    /// keeps sending input in stream pixels, so the host may encode a smaller picture under
    /// the bits-per-pixel floor (the resolution ladder, design D5). A viewer that does not
    /// offer it gets the full stream on every frame.
    pub const VIDEO_SCALED: &str = "video.scaled";
    /// The stage ledger (screen-share-under-100ms.md D8): after each frame's last shard the
    /// host sends its times for that frame in a `FrameTimes` datagram.
    pub const LEDGER: &str = "ledger";
    /// Clipboard text both ways (`clipboard` control messages, cmux-rd-proto `clipboard`):
    /// the host applies the viewer's text and sends its own only in a control session.
    pub const CLIPBOARD_TEXT: &str = "clipboard.text";
    /// With `clipboard.text`: PNG images and files too (`clipboard` messages with a `kind`,
    /// cmux-rd-proto `clipboard`), under the same control-only rule.
    pub const CLIPBOARD_MEDIA: &str = "clipboard.media";
    /// The viewer decodes H.264 Constrained Baseline only (OpenH264: the Linux and Windows
    /// viewers, the bench): an H.264 host encodes that profile for this session instead of
    /// High. A viewer that does not offer it (VideoToolbox) gets the host's profile.
    pub const H264_BASELINE: &str = "h264.baseline";
    /// The viewer's person asked for sharper text over a faster encode (Settings >
    /// Customize, `remoteDesktop.sharpLinuxText`): a Linux OpenH264 host codes the session in
    /// its switching screen usage, not camera usage. A viewer that does not offer it gets the
    /// host's shipped usage. `CMUX_RD_OPENH264_USAGE` on the host still wins.
    pub const SHARP_TEXT: &str = "video.sharp_text";
    /// The viewer's keyboard is a Mac's (Command, not Control, is its shortcut key): a Linux
    /// or Windows host sends Command as Control and a lone Command tap as Super
    /// (cmux-rd-host `mac_keys`), so Cmd+C, V, Z, T, W, L and F do there what they do on the
    /// Mac. A macOS host never offers it; a viewer that does not offer it gets its keys as sent.
    pub const KEYS_MAC: &str = "keys.mac";
    /// The desktop follows the viewer's pane while the session runs: the viewer sends
    /// `view_size` when its pane stops changing size, and a host that owns its desktop (a
    /// Linux host's virtual display, cmux-rd-host `x11_fit`) resizes it and answers `resized`
    /// before a keyframe at the new size. A host that cannot resize never offers it.
    pub const VIEW_RESIZE: &str = "view.resize";
    /// Every named cap.
    pub const ALL: [&str; 17] = [
        INPUT_SERVICE,
        TILE,
        UP_MEDIA,
        BULK,
        STREAM_OPEN,
        CLOCK,
        LINK_UDP,
        CURSOR,
        FEC_BLOCKS,
        VIDEO_SCALED,
        LEDGER,
        CLIPBOARD_TEXT,
        CLIPBOARD_MEDIA,
        H264_BASELINE,
        SHARP_TEXT,
        LTR,
        KEYS_MAC,
        VIEW_RESIZE,
    ];
}

/// Why a hello is refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServiceRefusal {
    /// The host does not serve this service (reason `"service"`).
    Service,
    /// Too many caps or a cap name too long (reason `"caps"`).
    Malformed,
}

impl ServiceRefusal {
    /// The `refused.reason` on the wire.
    pub fn reason(self) -> &'static str {
        match self {
            Self::Service => "service",
            Self::Malformed => "caps",
        }
    }
}

/// What the host answers in welcome.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Negotiated {
    pub service: String,
    /// The offered caps the host also supports, in the host's order.
    pub caps: Vec<String>,
}

/// Routes a hello: `services` the host serves, `host_caps` the features it
/// supports. Unknown offered caps are ignored (a newer viewer).
pub fn negotiate(
    service: &str,
    offered: &[String],
    services: &[&str],
    host_caps: &[&str],
) -> Result<Negotiated, ServiceRefusal> {
    if offered.len() > MAX_CAPS || offered.iter().any(|c| c.len() > MAX_CAP_LEN) {
        return Err(ServiceRefusal::Malformed);
    }
    if !services.contains(&service) {
        return Err(ServiceRefusal::Service);
    }
    let caps = host_caps
        .iter()
        .filter(|cap| offered.iter().any(|o| o == *cap))
        .map(|cap| (*cap).to_owned())
        .collect();
    Ok(Negotiated { service: service.to_owned(), caps })
}
