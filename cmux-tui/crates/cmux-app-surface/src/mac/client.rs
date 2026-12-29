//! The app's side: look up cmux's service, say hello, draw into the surfaces it hands over,
//! say which one holds a frame, read input. Single-threaded: the app's draw loop calls it.

use super::port::{self, MachError, Outgoing, ReceivePort};
use super::surface::Surface;
use super::sys::*;
use crate::proto::{self, Event, Frame, Hello, Surfaces};
use std::collections::VecDeque;
use std::ffi::{CString, c_void};

/// How long `connect` waits for the first surfaces.
const CONNECT_TIMEOUT_MS: u32 = 5000;
/// How long `begin_frame` waits for a buffer to come off screen before giving up on the frame. None: a
/// frame with no free buffer is skipped at once, so an app drawing faster than the display never stalls
/// (Doom's -timedemo went from 2,491 frames/s in its own window to 1,055 in the pane with a 50 ms wait).
const BUFFER_WAIT_MS: u64 = 0;

pub struct Client {
    port: ReceivePort,
    host: mach_port_t,
    generation: u32,
    buffers: Vec<Surface>,
    /// The set a resize replaced, kept until the next `begin_frame`.
    retired: Vec<Surface>,
    last: Option<usize>,
    drawing: Option<usize>,
    locked: bool,
    seq: u64,
    pending: VecDeque<Event>,
    gone: bool,
}

/// What `begin_frame` hands the app: draw into `pixels` (BGRA, `bytes_per_row` apart) or render
/// into `surface` on the GPU.
pub struct Target {
    pub pixels: *mut c_void,
    pub bytes_per_row: usize,
    pub width: u32,
    pub height: u32,
    pub index: u32,
    pub generation: u32,
    pub surface: IOSurfaceRef,
}

#[derive(Debug, PartialEq, Eq)]
pub enum BeginError {
    /// Every other buffer is still on screen: skip this frame.
    Busy,
    /// cmux went away.
    Gone,
}

impl Client {
    /// Connects to `service`, or to `$CMUX_APP_SURFACE` when `None`.
    pub fn connect(
        service: Option<&str>,
        width: u32,
        height: u32,
        flags: u32,
    ) -> Result<Self, MachError> {
        let name = match service {
            Some(s) => s.to_owned(),
            None => std::env::var(proto::ENV_SERVICE).map_err(|_| MachError(-3))?,
        };
        let name = CString::new(name).map_err(|_| MachError(-3))?;
        let mut host = MACH_PORT_NULL;
        // SAFETY: writes one send right.
        port::check(unsafe { bootstrap_look_up(bootstrap_port, name.as_ptr(), &mut host) })?;
        let port = ReceivePort::new()?;
        let mut previous = MACH_PORT_NULL;
        // SAFETY: asks for a dead-name notice on cmux's port, sent to our own port.
        unsafe {
            mach_port_request_notification(
                task_self(),
                host,
                MACH_NOTIFY_DEAD_NAME,
                0,
                port.0,
                MACH_MSG_TYPE_MAKE_SEND_ONCE,
                &mut previous,
            );
        }
        port::deallocate(previous);
        let mut client = Self {
            port,
            host,
            generation: 0,
            buffers: Vec::new(),
            retired: Vec::new(),
            last: None,
            drawing: None,
            locked: false,
            seq: 0,
            pending: VecDeque::new(),
            gone: false,
        };
        let hello =
            Hello { version: proto::VERSION, width, height, flags, pid: std::process::id() };
        port::send(
            &Outgoing {
                remote: host,
                remote_disposition: MACH_MSG_TYPE_COPY_SEND,
                local: client.port.0,
                local_disposition: MACH_MSG_TYPE_MAKE_SEND,
                id: proto::msg::HELLO,
                ports: &[],
                body: &hello.encode(),
            },
            CONNECT_TIMEOUT_MS,
        )?;
        let deadline =
            now_ns().saturating_add(u64::from(CONNECT_TIMEOUT_MS).saturating_mul(1_000_000));
        while client.buffers.is_empty() {
            let left = deadline.saturating_sub(now_ns()) / 1_000_000;
            if left == 0 || client.gone {
                return Err(MachError(MACH_RCV_TIMED_OUT));
            }
            client.pump(u32::try_from(left).unwrap_or(u32::MAX))?;
        }
        // The first surfaces are not a resize the app needs to hear about.
        client.pending.retain(|e| e.kind != proto::EVENT_RESIZE);
        Ok(client)
    }

    /// Reads every waiting message (waiting up to `timeout_ms` for the first).
    fn pump(&mut self, mut timeout_ms: u32) -> Result<(), MachError> {
        while let Some(mut msg) = port::receive(self.port.0, timeout_ms)? {
            timeout_ms = 0;
            match msg.id {
                proto::msg::SURFACES => {
                    let Some(s) = Surfaces::decode(msg.body()) else { continue };
                    let (ports, count) = msg.take_ports();
                    let buffers: Vec<Surface> = ports
                        .get(..count)
                        .unwrap_or(&[])
                        .iter()
                        .copied()
                        .filter_map(Surface::from_port)
                        .collect();
                    if buffers.len() != s.count as usize || buffers.is_empty() {
                        continue;
                    }
                    if self.locked {
                        self.end_frame_unlocked_only();
                    }
                    // The caller may still hold the old set's pixels: keep it mapped until the next frame.
                    self.retired = std::mem::replace(&mut self.buffers, buffers);
                    self.generation = s.generation;
                    self.last = None;
                    self.drawing = None;
                    self.pending.push_back(Event {
                        kind: proto::EVENT_RESIZE,
                        x: s.width as f32,
                        y: s.height as f32,
                        sent_at: now_ns(),
                        ..Event::default()
                    });
                }
                proto::msg::INPUT => {
                    if let Some(e) = Event::decode(msg.body()) {
                        self.pending.push_back(e);
                    }
                }
                MACH_NOTIFY_DEAD_NAME => {
                    if !self.gone {
                        // The notice carries one more reference to the dead name than our send right.
                        port::deallocate(self.host);
                    }
                    self.mark_gone();
                }
                _ => {}
            }
        }
        Ok(())
    }

    fn mark_gone(&mut self) {
        if !self.gone {
            self.gone = true;
            self.pending.push_back(Event {
                kind: proto::EVENT_CLOSE,
                sent_at: now_ns(),
                ..Event::default()
            });
        }
    }

    pub fn size(&self) -> (u32, u32) {
        self.buffers.first().map_or((0, 0), |b| (b.width(), b.height()))
    }

    /// The next buffer to draw into, locked for CPU writes unless `gpu`.
    pub fn begin_frame(&mut self, gpu: bool) -> Result<Target, BeginError> {
        if self.pump(0).is_err() {
            self.mark_gone();
        }
        if self.gone {
            return Err(BeginError::Gone);
        }
        self.retired.clear();
        let deadline = now_ns().saturating_add(BUFFER_WAIT_MS.saturating_mul(1_000_000));
        let index = loop {
            let found = proto::next_buffer(self.buffers.len(), self.last, |i| {
                self.buffers.get(i).is_some_and(Surface::in_use)
            });
            if let Some(i) = found {
                break i;
            }
            if now_ns() >= deadline {
                return Err(BeginError::Busy);
            }
            std::thread::sleep(std::time::Duration::from_micros(250));
        };
        let Some(buffer) = self.buffers.get(index) else { return Err(BeginError::Busy) };
        let pixels = if gpu { std::ptr::null_mut() } else { buffer.lock() };
        self.locked = !gpu;
        self.drawing = Some(index);
        Ok(Target {
            pixels,
            bytes_per_row: buffer.bytes_per_row(),
            width: buffer.width(),
            height: buffer.height(),
            index: u32::try_from(index).unwrap_or(u32::MAX),
            generation: self.generation,
            surface: buffer.raw(),
        })
    }

    fn end_frame_unlocked_only(&mut self) {
        if let (Some(i), true) = (self.drawing, self.locked)
            && let Some(b) = self.buffers.get(i)
        {
            b.unlock();
        }
        self.locked = false;
    }

    /// The buffer from `begin_frame` holds a whole frame: tell cmux to show it.
    pub fn end_frame(&mut self) -> Result<u64, BeginError> {
        let Some(index) = self.drawing else { return Err(BeginError::Busy) };
        self.end_frame_unlocked_only();
        self.drawing = None;
        self.last = Some(index);
        self.seq = self.seq.saturating_add(1);
        let frame = Frame {
            generation: self.generation,
            index: u32::try_from(index).unwrap_or(u32::MAX),
            seq: self.seq,
            drawn_at: now_ns(),
        };
        let sent = port::send(
            &Outgoing {
                remote: self.host,
                remote_disposition: MACH_MSG_TYPE_COPY_SEND,
                local: MACH_PORT_NULL,
                local_disposition: 0,
                id: proto::msg::FRAME,
                ports: &[],
                body: &frame.encode(),
            },
            0,
        );
        match sent {
            Ok(()) => Ok(self.seq),
            // cmux is behind: this frame is dropped, the next one goes.
            Err(MachError(MACH_SEND_TIMED_OUT)) => Ok(self.seq),
            Err(_) => {
                self.mark_gone();
                Err(BeginError::Gone)
            }
        }
    }

    /// The next input or resize event, waiting up to `timeout_ms` (0: just look).
    pub fn next_event(&mut self, timeout_ms: u32) -> Option<Event> {
        if self.pump(0).is_err() {
            self.mark_gone();
        }
        if self.pending.is_empty() && timeout_ms > 0 && self.pump(timeout_ms).is_err() {
            self.mark_gone();
        }
        self.pending.pop_front()
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        self.end_frame_unlocked_only();
        port::deallocate(self.host);
    }
}
