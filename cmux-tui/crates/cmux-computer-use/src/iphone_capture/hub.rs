//! The capture hub: one session per phone, its stills, its frame connections and the reaper
//! that stops idle sessions ([`super`] has the wire and the rules).

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{
    Backend, DEVICE_WAIT, Failure, Frame, FrameHeader, FrameSink, LINGER, MAX_IN_FLIGHT, MAX_WAIT,
    Request, SECRET_WAIT, Stream, WRITE_WAIT, Want, pick_device, shape_matches,
};

/// A phone's session in the hub.
struct Phone {
    unique_id: String,
    /// Some while it runs (None: starting, or ended).
    stream: Option<Box<dyn Stream>>,
    starting: bool,
    /// Why it ended, for requests that wait on it.
    ended: Option<Failure>,
    latest: Option<(u64, Arc<Frame>, Instant)>,
    seq: u64,
    points: Option<(f64, f64)>,
    watchers: usize,
    last_use: Instant,
    /// Bumped each start, so a stale sink of an earlier session delivers nothing.
    generation: u64,
}

#[derive(Default)]
struct State {
    phones: HashMap<String, Phone>,
    /// Frame connection secrets not yet used: secret -> (udid, issued).
    tickets: HashMap<String, (String, Instant)>,
    port: Option<u16>,
    in_flight: usize,
    closed: bool,
}

struct Shared {
    state: Mutex<State>,
    changed: Condvar,
    linger: Duration,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn wait_until<'a>(
        &self,
        guard: MutexGuard<'a, State>,
        deadline: Instant,
    ) -> (MutexGuard<'a, State>, bool) {
        let now = Instant::now();
        if now >= deadline {
            return (guard, false);
        }
        let (guard, timeout) = self
            .changed
            .wait_timeout(guard, deadline - now)
            .unwrap_or_else(PoisonError::into_inner);
        (guard, !timeout.timed_out())
    }
}

/// When an idle phone's session stops: `linger` after its last request, unless a frame
/// connection is open (then never while it is).
pub fn stop_at(watchers: usize, last_use: Instant, linger: Duration) -> Option<Instant> {
    (watchers == 0).then(|| last_use + linger)
}

/// The sessions of every phone, their frame connections and the reaper.
#[derive(Clone)]
pub struct Hub {
    backend: Arc<dyn Backend>,
    shared: Arc<Shared>,
}

struct Sink {
    shared: std::sync::Weak<Shared>,
    udid: String,
    generation: u64,
}

impl FrameSink for Sink {
    fn frame(&self, frame: Frame) {
        let Some(shared) = self.shared.upgrade() else { return };
        if !frame.valid() {
            return;
        }
        let mut state = shared.lock();
        let Some(phone) = state.phones.get_mut(&self.udid) else { return };
        if phone.generation != self.generation || phone.ended.is_some() {
            return;
        }
        if phone.latest.is_none()
            && let Some(points) = phone.points
            && !shape_matches(frame.width, frame.height, points)
        {
            phone.ended = Some(Failure::Mismatch);
            let stream = phone.stream.take();
            drop(state);
            shared.changed.notify_all();
            stop_elsewhere(stream);
            return;
        }
        phone.seq += 1;
        phone.latest = Some((phone.seq, Arc::new(frame), Instant::now()));
        drop(state);
        shared.changed.notify_all();
    }

    fn ended(&self) {
        let Some(shared) = self.shared.upgrade() else { return };
        let mut state = shared.lock();
        let Some(phone) = state.phones.get_mut(&self.udid) else { return };
        if phone.generation != self.generation {
            return;
        }
        phone.ended.get_or_insert(Failure::NoFrame);
        let stream = phone.stream.take();
        drop(state);
        shared.changed.notify_all();
        stop_elsewhere(stream);
    }
}

/// Stops a session off the thread that noticed its end: the capture queue a frame arrived on (the
/// platform's stop waits for that queue) or a notification's.
fn stop_elsewhere(stream: Option<Box<dyn Stream>>) {
    let Some(stream) = stream else { return };
    let _ = std::thread::Builder::new()
        .name("cmux-cu-iphone-capture-stop".into())
        .spawn(move || drop(stream));
}

impl Hub {
    pub fn new(backend: Arc<dyn Backend>) -> Hub {
        Hub::with_linger(backend, LINGER)
    }

    /// A hub whose idle sessions stop `linger` after their last request (tests use a short one).
    pub fn with_linger(backend: Arc<dyn Backend>, linger: Duration) -> Hub {
        let shared = Arc::new(Shared { state: Mutex::default(), changed: Condvar::new(), linger });
        let hub = Hub { backend, shared };
        hub.start_reaper();
        hub
    }

    /// Ends every session and the reaper (the worker is stopping).
    pub fn close(&self) {
        let streams: Vec<Box<dyn Stream>> = {
            let mut state = self.shared.lock();
            state.closed = true;
            state.phones.values_mut().filter_map(|phone| phone.stream.take()).collect()
        };
        self.shared.changed.notify_all();
        drop(streams);
    }

    /// Whether `udid`'s session is running (tests and the worker's own checks).
    pub fn running(&self, udid: &str) -> bool {
        self.shared.lock().phones.get(udid).is_some_and(|phone| phone.stream.is_some())
    }

    /// The answer to one request.
    pub fn handle(&self, request: &Value) -> Result<Value, Failure> {
        if let Some(answer) = super::camera::answer(self.backend.as_ref(), request) {
            return answer;
        }
        match Request::parse(request)? {
            Request::Still { want, path, wait } => self.still(&want, &path, wait),
            Request::Watch { want } => self.watch(&want),
        }
    }

    /// Answers `request` on its own thread (a still waits for a frame), at most
    /// [`MAX_IN_FLIGHT`] at once; `answer` gets the result.
    pub fn submit(
        &self,
        request: Value,
        answer: impl FnOnce(Result<Value, Failure>) + Send + 'static,
    ) {
        {
            let mut state = self.shared.lock();
            if state.in_flight >= MAX_IN_FLIGHT {
                drop(state);
                return answer(Err(Failure::Failed("too many screen captures at once".into())));
            }
            state.in_flight += 1;
        }
        let hub = self.clone();
        let answer = Arc::new(Mutex::new(Some(answer)));
        let fallback = Arc::clone(&answer);
        let spawned =
            std::thread::Builder::new().name("cmux-cu-iphone-capture".into()).spawn(move || {
                let result = hub.handle(&request);
                hub.shared.lock().in_flight -= 1;
                if let Some(answer) = answer.lock().unwrap_or_else(PoisonError::into_inner).take() {
                    answer(result);
                }
            });
        if spawned.is_err() {
            self.shared.lock().in_flight -= 1;
            if let Some(answer) = fallback.lock().unwrap_or_else(PoisonError::into_inner).take() {
                answer(Err(Failure::Failed("could not start a capture thread".into())));
            }
        }
    }

    fn still(&self, want: &Want, path: &std::path::Path, wait: Duration) -> Result<Value, Failure> {
        let deadline = Instant::now() + wait;
        self.ensure(want)?;
        let mut state = self.shared.lock();
        let (frame, at) = loop {
            let phone = state.phones.get_mut(&want.udid).ok_or(Failure::NoFrame)?;
            phone.last_use = Instant::now();
            if let Some(failure) = &phone.ended {
                return Err(failure.clone());
            }
            if let Some((_, frame, at)) = &phone.latest {
                break (Arc::clone(frame), *at);
            }
            let (next, _) = self.shared.wait_until(state, deadline);
            state = next;
            if Instant::now() >= deadline {
                let phone = state.phones.get(&want.udid);
                match phone.and_then(|phone| phone.latest.as_ref()) {
                    Some((_, frame, at)) => break (Arc::clone(frame), *at),
                    None => return Err(Failure::NoFrame),
                }
            }
        };
        drop(state);
        let png = frame.png().map_err(Failure::Failed)?;
        std::fs::write(path, png).map_err(|error| {
            Failure::Failed(format!("cannot write {}: {error}", path.display()))
        })?;
        Ok(json!({
            "path": path.display().to_string(),
            "width": frame.width,
            "height": frame.height,
            "age_ms": u64::try_from(at.elapsed().as_millis()).unwrap_or(u64::MAX),
        }))
    }

    fn watch(&self, want: &Want) -> Result<Value, Failure> {
        self.ensure(want)?;
        let port = self.listen()?;
        let secret = secret().ok_or_else(|| Failure::Failed("no random source".into()))?;
        let mut state = self.shared.lock();
        let now = Instant::now();
        state.tickets.retain(|_, (_, issued)| now.duration_since(*issued) < SECRET_WAIT * 2);
        state.tickets.insert(secret.clone(), (want.udid.clone(), now));
        if let Some(phone) = state.phones.get_mut(&want.udid) {
            phone.last_use = now;
        }
        Ok(json!({"port": port, "secret": secret}))
    }

    /// Starts `want`'s session unless it runs; refuses what [`pick_device`] and the grant refuse.
    fn ensure(&self, want: &Want) -> Result<(), Failure> {
        {
            let mut state = self.shared.lock();
            loop {
                if state.closed {
                    return Err(Failure::Unavailable);
                }
                match state.phones.get_mut(&want.udid) {
                    Some(phone) if phone.starting => {
                        let deadline = Instant::now() + DEVICE_WAIT + MAX_WAIT;
                        let (next, _) = self.shared.wait_until(state, deadline);
                        state = next;
                    }
                    Some(phone) if phone.stream.is_some() && phone.ended.is_none() => {
                        phone.last_use = Instant::now();
                        if phone.points.is_none() {
                            phone.points = want.points;
                        }
                        return Ok(());
                    }
                    _ => break,
                }
            }
            let generation = state.phones.get(&want.udid).map_or(0, |phone| phone.generation) + 1;
            state.phones.insert(
                want.udid.clone(),
                Phone {
                    unique_id: String::new(),
                    stream: None,
                    starting: true,
                    ended: None,
                    latest: None,
                    seq: 0,
                    points: want.points,
                    watchers: 0,
                    last_use: Instant::now(),
                    generation,
                },
            );
        }
        let started = self.start(want);
        let mut state = self.shared.lock();
        let result = match (started, state.phones.get_mut(&want.udid)) {
            (Ok((unique_id, stream)), Some(phone)) => {
                phone.unique_id = unique_id;
                phone.stream = Some(stream);
                phone.starting = false;
                Ok(())
            }
            (Ok(_), None) => Err(Failure::NoFrame),
            (Err(failure), _) => {
                state.phones.remove(&want.udid);
                Err(failure)
            }
        };
        drop(state);
        self.shared.changed.notify_all();
        result
    }

    fn start(&self, want: &Want) -> Result<(String, Box<dyn Stream>), Failure> {
        if self.backend.camera() != super::Camera::Granted {
            return Err(Failure::Permission);
        }
        let devices = self.backend.devices(&want.device_name, DEVICE_WAIT);
        let device = pick_device(&devices, &want.device_name)?;
        let generation = {
            let state = self.shared.lock();
            let taken = state.phones.iter().any(|(udid, phone)| {
                udid != &want.udid && phone.unique_id == device.unique_id && phone.ended.is_none()
            });
            if taken {
                return Err(Failure::Ambiguous(want.device_name.clone()));
            }
            state.phones.get(&want.udid).map_or(0, |phone| phone.generation)
        };
        let sink = Arc::new(Sink {
            shared: Arc::downgrade(&self.shared),
            udid: want.udid.clone(),
            generation,
        });
        let stream = self.backend.open(&device.unique_id, sink)?;
        Ok((device.unique_id.clone(), stream))
    }

    /// The frame connections' port, listening from the first watch on.
    fn listen(&self) -> Result<u16, Failure> {
        if let Some(port) = self.shared.lock().port {
            return Ok(port);
        }
        let listener = TcpListener::bind(("127.0.0.1", 0))
            .map_err(|error| Failure::Failed(format!("cannot listen for frames: {error}")))?;
        let port = listener
            .local_addr()
            .map_err(|error| Failure::Failed(format!("cannot listen for frames: {error}")))?
            .port();
        {
            let mut state = self.shared.lock();
            if let Some(port) = state.port {
                return Ok(port);
            }
            state.port = Some(port);
        }
        let hub = self.clone();
        let spawned =
            std::thread::Builder::new().name("cmux-cu-iphone-frames".into()).spawn(move || {
                for connection in listener.incoming() {
                    if hub.shared.lock().closed {
                        return;
                    }
                    let Ok(connection) = connection else { continue };
                    let hub = hub.clone();
                    let _ = std::thread::Builder::new()
                        .name("cmux-cu-iphone-frame-out".into())
                        .spawn(move || hub.serve(connection));
                }
            });
        if spawned.is_err() {
            self.shared.lock().port = None;
            return Err(Failure::Failed("could not start the frame listener".into()));
        }
        Ok(port)
    }

    /// One frame connection: its secret, then the phone's frames until it or the session ends.
    fn serve(&self, mut connection: TcpStream) {
        let _ = connection.set_read_timeout(Some(SECRET_WAIT));
        // A reader that stops reading would hold `write_all` (and the session) forever.
        if connection.set_write_timeout(Some(WRITE_WAIT)).is_err() {
            let _ = connection.shutdown(Shutdown::Both);
            return;
        }
        let Some(udid) = read_secret(&mut connection).and_then(|secret| {
            let mut state = self.shared.lock();
            let (udid, issued) = state.tickets.remove(&secret)?;
            (issued.elapsed() < SECRET_WAIT * 2).then_some(udid)
        }) else {
            let _ = connection.shutdown(Shutdown::Both);
            return;
        };
        {
            let mut state = self.shared.lock();
            match state.phones.get_mut(&udid) {
                Some(phone) if phone.ended.is_none() => phone.watchers += 1,
                _ => {
                    drop(state);
                    let _ = connection.shutdown(Shutdown::Both);
                    return;
                }
            }
        }
        // The reader half only notices the app closing (it sends nothing after the secret).
        let closed = Arc::new(std::sync::atomic::AtomicBool::new(false));
        if let Ok(mut reader) = connection.try_clone() {
            let _ = reader.set_read_timeout(None);
            let (closed, shared) = (Arc::clone(&closed), Arc::downgrade(&self.shared));
            let _ = std::thread::Builder::new().name("cmux-cu-iphone-frame-in".into()).spawn(
                move || {
                    let mut sink = [0u8; 64];
                    while matches!(reader.read(&mut sink), Ok(n) if n > 0) {}
                    closed.store(true, std::sync::atomic::Ordering::SeqCst);
                    if let Some(shared) = shared.upgrade() {
                        // Wake the writer under the lock, so it cannot miss this.
                        let _state = shared.lock();
                        shared.changed.notify_all();
                    }
                },
            );
        }
        let mut sent = 0u64;
        loop {
            let frame = {
                let mut state = self.shared.lock();
                loop {
                    if closed.load(std::sync::atomic::Ordering::SeqCst) || state.closed {
                        break None;
                    }
                    let Some(phone) = state.phones.get(&udid) else { break None };
                    if phone.ended.is_some() {
                        break None;
                    }
                    if let Some((seq, frame, _)) = &phone.latest
                        && *seq > sent
                    {
                        break Some((*seq, Arc::clone(frame)));
                    }
                    state = self.shared.changed.wait(state).unwrap_or_else(PoisonError::into_inner);
                }
            };
            let Some((seq, frame)) = frame else { break };
            sent = seq;
            let header = FrameHeader::of(&frame, seq);
            let Some(rows) = frame.pixels.bytes().get(..header.payload_len as usize) else { break };
            if connection
                .write_all(&header.encode())
                .and_then(|()| connection.write_all(rows))
                .is_err()
            {
                break;
            }
        }
        let _ = connection.shutdown(Shutdown::Both);
        let mut state = self.shared.lock();
        if let Some(phone) = state.phones.get_mut(&udid) {
            phone.watchers = phone.watchers.saturating_sub(1);
        }
        drop(state);
        self.shared.changed.notify_all();
    }

    /// Stops idle sessions at their deadline ([`stop_at`]), waiting on the hub's changes.
    fn start_reaper(&self) {
        let shared = Arc::downgrade(&self.shared);
        let _ = std::thread::Builder::new().name("cmux-cu-iphone-capture-reaper".into()).spawn(
            move || {
                loop {
                    let Some(shared) = shared.upgrade() else { return };
                    let mut state = shared.lock();
                    if state.closed {
                        return;
                    }
                    let now = Instant::now();
                    let linger = shared.linger;
                    let mut stopped: Vec<Box<dyn Stream>> = Vec::new();
                    let mut next: Option<Instant> = None;
                    state.phones.retain(|_, phone| {
                        if phone.starting {
                            return true;
                        }
                        if phone.ended.is_some() && phone.watchers == 0 {
                            // An ended session stays to answer its waiters until its linger.
                            if now >= phone.last_use + linger {
                                return false;
                            }
                        }
                        match stop_at(phone.watchers, phone.last_use, linger) {
                            Some(at) if at <= now => {
                                if let Some(stream) = phone.stream.take() {
                                    stopped.push(stream);
                                }
                                false
                            }
                            Some(at) => {
                                next = Some(next.map_or(at, |next| next.min(at)));
                                true
                            }
                            None => true,
                        }
                    });
                    let changed = !stopped.is_empty();
                    let state = match next {
                        Some(at) => shared.wait_until(state, at).0,
                        None if changed => state,
                        None => shared.changed.wait(state).unwrap_or_else(PoisonError::into_inner),
                    };
                    drop(state);
                    drop(stopped);
                    if changed {
                        shared.changed.notify_all();
                    }
                }
            },
        );
    }
}

/// The secret line a frame connection opens with.
fn read_secret(connection: &mut TcpStream) -> Option<String> {
    let mut line = Vec::with_capacity(33);
    let mut byte = [0u8; 1];
    while line.len() <= 64 {
        match connection.read(&mut byte) {
            Ok(1) if byte[0] == b'\n' => return String::from_utf8(line).ok(),
            Ok(1) => line.push(byte[0]),
            _ => return None,
        }
    }
    None
}

/// 16 random bytes as hex.
fn secret() -> Option<String> {
    let mut bytes = [0u8; 16];
    #[cfg(unix)]
    {
        std::fs::File::open("/dev/urandom").ok()?.read_exact(&mut bytes).ok()?;
    }
    #[cfg(not(unix))]
    {
        use std::hash::{BuildHasher, Hasher};
        for half in bytes.chunks_mut(8) {
            let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
            hasher.write_u128(Instant::now().elapsed().as_nanos());
            half.copy_from_slice(&hasher.finish().to_le_bytes());
        }
    }
    Some(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}
