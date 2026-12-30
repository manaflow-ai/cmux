//! cmux's side: a bootstrap service an app connects to, the surfaces it hands the app, frames
//! back, input out. Every method takes `&self`, so one thread can block in [`Host::poll`] while
//! the UI thread resizes and sends input.

use super::port::{self, Incoming, MachError, Outgoing, ReceivePort};
use super::surface::Surface;
use super::sys::*;
use crate::proto::{self, Event, Frame, Hello, Surfaces};
use std::ffi::CString;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};

/// Largest side cmux makes a surface at.
pub const MAX_SIDE: u32 = 8192;
/// How long a send to the app may wait on a full queue before the message is dropped.
const SEND_TIMEOUT_MS: u32 = 20;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostEvent {
    /// An app said hello and has its first surfaces.
    Connected { pid: u32, width: u32, height: u32, generation: u32 },
    /// Buffer `index` of `generation` holds a new frame: show it.
    Frame { generation: u32, index: u32, seq: u64, drawn_at: u64, received_at: u64 },
    /// The app's port died (it exited or closed).
    Disconnected,
}

struct Generation {
    id: u32,
    surfaces: Vec<Arc<Surface>>,
}

#[derive(Default)]
struct State {
    app: mach_port_t,
    hello: Option<Hello>,
    pane: (u32, u32),
    count: usize,
    current: Option<Generation>,
    /// The generation before a resize, still shown until the app's first frame in the new one.
    previous: Option<Generation>,
    next_generation: u32,
}

pub struct Host {
    port: ReceivePort,
    service: CString,
    state: Mutex<State>,
}

static SERVICES: AtomicU32 = AtomicU32::new(0);

impl Host {
    /// Checks in a fresh bootstrap service. Hand its name to the app in `CMUX_APP_SURFACE`.
    pub fn new(pane: (u32, u32), buffers: usize) -> Result<Self, MachError> {
        let n = SERVICES.fetch_add(1, Ordering::Relaxed);
        let name = format!("com.cmux.app-surface.{}.{n}", std::process::id());
        let service = CString::new(name).map_err(|_| MachError(-1))?;
        let mut right = MACH_PORT_NULL;
        // SAFETY: bootstrap_port is the process's bootstrap; writes one receive right.
        check(unsafe { bootstrap_check_in(bootstrap_port, service.as_ptr(), &mut right) })?;
        let state = State {
            pane,
            count: buffers.clamp(2, proto::MAX_BUFFERS),
            next_generation: 1,
            ..State::default()
        };
        Ok(Self { port: ReceivePort::adopt(right), service, state: Mutex::new(state) })
    }

    pub fn service(&self) -> &str {
        self.service.to_str().unwrap_or_default()
    }

    pub fn service_cstr(&self) -> &std::ffi::CStr {
        &self.service
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Waits up to `timeout_ms` for the next thing the app did. Messages that need no caller
    /// action (a hello replaced, a stale frame) are handled here and the wait goes on.
    pub fn poll(&self, timeout_ms: u32) -> Result<Option<HostEvent>, MachError> {
        let deadline = now_ns().saturating_add(u64::from(timeout_ms).saturating_mul(1_000_000));
        loop {
            let left =
                u32::try_from(deadline.saturating_sub(now_ns()) / 1_000_000).unwrap_or(u32::MAX);
            let Some(msg) = port::receive(self.port.0, left)? else { return Ok(None) };
            if let Some(event) = self.handle(msg)? {
                return Ok(Some(event));
            }
            if now_ns() >= deadline {
                return Ok(None);
            }
        }
    }

    fn handle(&self, mut msg: Incoming) -> Result<Option<HostEvent>, MachError> {
        match msg.id {
            proto::msg::HELLO => {
                let Some(hello) = Hello::decode(msg.body()) else { return Ok(None) };
                let app = msg.take_reply();
                if app == MACH_PORT_NULL || hello.version != proto::VERSION {
                    port::deallocate(app);
                    return Ok(None);
                }
                let mut state = self.lock();
                port::deallocate(std::mem::replace(&mut state.app, app));
                state.hello = Some(hello);
                state.previous = None;
                let mut previous = MACH_PORT_NULL;
                // SAFETY: asks for a dead-name notice on `app`, sent to our own port.
                unsafe {
                    mach_port_request_notification(
                        task_self(),
                        app,
                        MACH_NOTIFY_DEAD_NAME,
                        0,
                        self.port.0,
                        MACH_MSG_TYPE_MAKE_SEND_ONCE,
                        &mut previous,
                    );
                }
                port::deallocate(previous);
                let (width, height) = proto::surface_size(&hello, state.pane, MAX_SIDE);
                let generation = Self::send_surfaces(&mut state, width, height)?;
                Ok(Some(HostEvent::Connected { pid: hello.pid, width, height, generation }))
            }
            proto::msg::FRAME => {
                let Some(frame) = Frame::decode(msg.body()) else { return Ok(None) };
                let received_at = now_ns();
                let mut state = self.lock();
                let current = state.current.as_ref().map(|g| g.id);
                if current == Some(frame.generation) {
                    state.previous = None;
                } else if state.previous.as_ref().map(|g| g.id) != Some(frame.generation) {
                    return Ok(None);
                }
                Ok(Some(HostEvent::Frame {
                    generation: frame.generation,
                    index: frame.index,
                    seq: frame.seq,
                    drawn_at: frame.drawn_at,
                    received_at,
                }))
            }
            MACH_NOTIFY_DEAD_NAME => {
                // Body: NDR record (8 bytes), then the dead name.
                let dead =
                    msg.body().get(8..12).and_then(|b| b.try_into().ok()).map(u32::from_ne_bytes);
                let mut state = self.lock();
                if dead != Some(state.app) {
                    // An app replaced by a newer hello: drop the notice's reference, keep going.
                    port::deallocate(dead.unwrap_or(MACH_PORT_NULL));
                    return Ok(None);
                }
                // The notice carries one more reference to the dead name than our send right.
                port::deallocate(state.app);
                port::deallocate(std::mem::replace(&mut state.app, MACH_PORT_NULL));
                state.hello = None;
                Ok(Some(HostEvent::Disconnected))
            }
            _ => Ok(None),
        }
    }

    fn send_surfaces(state: &mut State, width: u32, height: u32) -> Result<u32, MachError> {
        let surfaces: Vec<Arc<Surface>> =
            (0..state.count).filter_map(|_| Surface::new(width, height).map(Arc::new)).collect();
        if surfaces.len() != state.count {
            return Err(MachError(-2));
        }
        let id = state.next_generation;
        state.next_generation = state.next_generation.saturating_add(1);
        let mut port_buf = [(MACH_PORT_NULL, 0u32); proto::MAX_BUFFERS];
        let mut port_len = 0usize;
        for s in &surfaces {
            if let Some(slot) = port_buf.get_mut(port_len) {
                *slot = (s.port(), MACH_MSG_TYPE_MOVE_SEND);
                port_len = port_len.saturating_add(1);
            }
        }
        let ports = port_buf.get(..port_len).unwrap_or(&[]);
        let count = u32::try_from(surfaces.len()).unwrap_or(u32::MAX);
        let body = Surfaces { generation: id, width, height, count }.encode();
        let sent = port::send(
            &Outgoing {
                remote: state.app,
                remote_disposition: MACH_MSG_TYPE_COPY_SEND,
                local: MACH_PORT_NULL,
                local_disposition: 0,
                id: proto::msg::SURFACES,
                ports,
                body: &body,
            },
            SEND_TIMEOUT_MS.saturating_mul(10),
        );
        if sent.is_err() {
            for &(p, _) in ports {
                port::deallocate(p);
            }
        }
        sent?;
        state.previous = state.current.replace(Generation { id, surfaces });
        Ok(id)
    }

    /// The pane changed size (pixels). A resizable app gets new surfaces at that size and
    /// `Some(generation)` comes back; a fixed-size app keeps its own and cmux scales it.
    pub fn resize(&self, width: u32, height: u32) -> Result<Option<u32>, MachError> {
        let mut state = self.lock();
        state.pane = (width, height);
        let Some(hello) = state.hello else { return Ok(None) };
        let size = proto::surface_size(&hello, state.pane, MAX_SIDE);
        let unchanged = state
            .current
            .as_ref()
            .and_then(|g| g.surfaces.first())
            .map(|s| (s.width(), s.height()));
        if unchanged == Some(size) {
            return Ok(None);
        }
        Self::send_surfaces(&mut state, size.0, size.1).map(Some)
    }

    /// The surface behind a frame, while its generation is current or just replaced.
    pub fn buffer(&self, generation: u32, index: u32) -> Option<Arc<Surface>> {
        let state = self.lock();
        [state.current.as_ref(), state.previous.as_ref()]
            .into_iter()
            .flatten()
            .find(|g| g.id == generation)
            .and_then(|g| g.surfaces.get(index as usize).cloned())
    }

    /// Sends one input event to the app. Stamps `sent_at` when the caller left it 0.
    pub fn send(&self, event: &Event) -> Result<(), MachError> {
        let app = self.lock().app;
        if app == MACH_PORT_NULL {
            return Err(MachError(MACH_SEND_INVALID_DEST));
        }
        let mut event = *event;
        if event.sent_at == 0 {
            event.sent_at = now_ns();
        }
        port::send(
            &Outgoing {
                remote: app,
                remote_disposition: MACH_MSG_TYPE_COPY_SEND,
                local: MACH_PORT_NULL,
                local_disposition: 0,
                id: proto::msg::INPUT,
                ports: &[],
                body: &event.encode(),
            },
            SEND_TIMEOUT_MS,
        )
    }

    pub fn connected(&self) -> bool {
        self.lock().app != MACH_PORT_NULL
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        let state = self.lock();
        port::deallocate(state.app);
    }
}

fn check(kr: kern_return_t) -> Result<(), MachError> {
    port::check(kr)
}
