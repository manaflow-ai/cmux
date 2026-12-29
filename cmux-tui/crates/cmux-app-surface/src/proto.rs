//! The app surface protocol: four messages and one event shape.
//!
//! The transport (mach messages carrying IOSurface ports on macOS) lives in `mac/`. This module
//! is the part every platform shares: message ids, the fixed little-endian bodies, and the
//! event the app reads. Keeping it plain data keeps it testable on Linux CI.
//!
//! - `HELLO` app -> cmux: the app's reply port (a port descriptor), protocol version, the size it
//!   wants and whether it can draw at any size.
//! - `SURFACES` cmux -> app: N IOSurface ports (descriptors), their generation and size. Sent on
//!   connect and again on every resize; a new generation replaces the old set.
//! - `FRAME` app -> cmux: "buffer `index` of `generation` holds frame `seq`". cmux shows it.
//! - `INPUT` cmux -> app: one [`Event`] (key, mouse, scroll, focus, close).
//!
//! Buffer reuse needs no message: the app draws into a buffer that is neither the one it last
//! sent nor in use by the window server (`IOSurfaceIsInUse`), so a buffer on screen is never
//! overwritten.

/// Bumped on any incompatible change to a body below.
pub const VERSION: u32 = 1;

/// Environment variable naming the bootstrap service an app connects to.
pub const ENV_SERVICE: &str = "CMUX_APP_SURFACE";

/// Most buffers in one generation (a ring of three is the default).
pub const MAX_BUFFERS: usize = 4;

/// Message ids (`msgh_id`). Offset so a stray message on the port is easy to tell apart.
pub mod msg {
    pub const HELLO: i32 = 0x0c3a_0001;
    pub const SURFACES: i32 = 0x0c3a_0002;
    pub const FRAME: i32 = 0x0c3a_0003;
    pub const INPUT: i32 = 0x0c3a_0004;
}

/// `Hello.flags`: the app draws at whatever size cmux gives it, so a pane resize makes new
/// surfaces at the pane's pixel size. Without it cmux keeps the app's size and scales on the GPU.
pub const HELLO_RESIZABLE: u32 = 1;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Hello {
    pub version: u32,
    pub width: u32,
    pub height: u32,
    pub flags: u32,
    pub pid: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Surfaces {
    pub generation: u32,
    pub width: u32,
    pub height: u32,
    pub count: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Frame {
    pub generation: u32,
    pub index: u32,
    pub seq: u64,
    /// `mach_absolute_time` (or the platform's monotonic clock) when the app finished drawing.
    pub drawn_at: u64,
}

/// What the app reads from `cmux_app_surface_poll_event`. `repr(C)`: it is the C ABI struct too.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Event {
    /// One of the `EVENT_*` kinds.
    pub kind: u32,
    /// Key: the macOS virtual key code. Mouse button: 0 left, 1 right, 2 other.
    pub code: u32,
    /// 1 down, 0 up (keys and buttons).
    pub down: u32,
    /// `NSEvent.ModifierFlags` raw value, device-independent bits only.
    pub modifiers: u32,
    /// Pointer position in surface pixels, top-left origin; scroll deltas for `EVENT_SCROLL`;
    /// the new size for `EVENT_RESIZE`.
    pub x: f32,
    pub y: f32,
    /// cmux's monotonic clock when it sent the event, for latency marks.
    pub sent_at: u64,
}

pub const EVENT_NONE: u32 = 0;
pub const EVENT_KEY: u32 = 1;
pub const EVENT_MOUSE_MOVE: u32 = 2;
pub const EVENT_MOUSE_BUTTON: u32 = 3;
pub const EVENT_SCROLL: u32 = 4;
/// Local to the app library: new surfaces arrived (`x`, `y` = width, height).
pub const EVENT_RESIZE: u32 = 5;
/// The pane closed or cmux went away: the app should exit.
pub const EVENT_CLOSE: u32 = 6;
/// `down` 1: the pane took focus; 0: it lost it.
pub const EVENT_FOCUS: u32 = 7;

fn put_u32(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}
fn put_u64(out: &mut Vec<u8>, v: u64) {
    out.extend_from_slice(&v.to_le_bytes());
}

struct Reader<'a> {
    bytes: &'a [u8],
}

impl Reader<'_> {
    fn u32(&mut self) -> Option<u32> {
        let (head, rest) = self.bytes.split_first_chunk::<4>()?;
        self.bytes = rest;
        Some(u32::from_le_bytes(*head))
    }
    fn u64(&mut self) -> Option<u64> {
        let (head, rest) = self.bytes.split_first_chunk::<8>()?;
        self.bytes = rest;
        Some(u64::from_le_bytes(*head))
    }
    fn f32(&mut self) -> Option<f32> {
        self.u32().map(f32::from_bits)
    }
}

impl Hello {
    pub const LEN: usize = 20;
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(Self::LEN);
        for v in [self.version, self.width, self.height, self.flags, self.pid] {
            put_u32(&mut out, v);
        }
        out
    }
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let mut r = Reader { bytes };
        Some(Self {
            version: r.u32()?,
            width: r.u32()?,
            height: r.u32()?,
            flags: r.u32()?,
            pid: r.u32()?,
        })
    }
}

impl Surfaces {
    pub const LEN: usize = 16;
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(Self::LEN);
        for v in [self.generation, self.width, self.height, self.count] {
            put_u32(&mut out, v);
        }
        out
    }
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let mut r = Reader { bytes };
        let s = Self { generation: r.u32()?, width: r.u32()?, height: r.u32()?, count: r.u32()? };
        (s.count as usize <= MAX_BUFFERS).then_some(s)
    }
}

impl Frame {
    pub const LEN: usize = 24;
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(Self::LEN);
        put_u32(&mut out, self.generation);
        put_u32(&mut out, self.index);
        put_u64(&mut out, self.seq);
        put_u64(&mut out, self.drawn_at);
        out
    }
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let mut r = Reader { bytes };
        Some(Self { generation: r.u32()?, index: r.u32()?, seq: r.u64()?, drawn_at: r.u64()? })
    }
}

impl Event {
    pub const LEN: usize = 32;
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(Self::LEN);
        for v in
            [self.kind, self.code, self.down, self.modifiers, self.x.to_bits(), self.y.to_bits()]
        {
            put_u32(&mut out, v);
        }
        put_u64(&mut out, self.sent_at);
        out
    }
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let mut r = Reader { bytes };
        Some(Self {
            kind: r.u32()?,
            code: r.u32()?,
            down: r.u32()?,
            modifiers: r.u32()?,
            x: r.f32()?,
            y: r.f32()?,
            sent_at: r.u64()?,
        })
    }
}

/// The size cmux makes surfaces at: the pane's pixel size for a resizable app, else the app's
/// own size (cmux scales that on the GPU). Never zero, never past `max` per side.
pub fn surface_size(hello: &Hello, pane: (u32, u32), max: u32) -> (u32, u32) {
    let (w, h) =
        if hello.flags & HELLO_RESIZABLE != 0 { pane } else { (hello.width, hello.height) };
    (w.clamp(1, max), h.clamp(1, max))
}

/// Which buffer the app draws next: the first after `last` (round robin) that is not `last`
/// itself and not in use by the window server. `None` when every other buffer is on screen.
pub fn next_buffer(
    count: usize,
    last: Option<usize>,
    in_use: impl Fn(usize) -> bool,
) -> Option<usize> {
    if count == 0 {
        return None;
    }
    let start = last.map_or(0, |l| l.saturating_add(1));
    (0..count)
        .filter_map(|i| start.saturating_add(i).checked_rem(count))
        .find(|&i| Some(i) != last && !in_use(i))
}

#[cfg(test)]
#[path = "proto_tests.rs"]
mod tests;
