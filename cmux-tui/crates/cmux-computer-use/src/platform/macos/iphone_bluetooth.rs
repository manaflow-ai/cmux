//! The Mac as a classic Bluetooth HID device (keyboard and pointer) for iPhone Use's `bluetooth`
//! driver ([`crate::iphone_bluetooth`]), through CoreBluetooth's private `CBClassicManager`: it
//! publishes the HID service record (cmux-phone-core's, in bluetoothd's own form), connects to a
//! paired iPhone, opens the HID control (PSM 0x11) and interrupt (PSM 0x13) channels at once (the
//! phone drops an ACL link that opens no profile within about a second), answers the control
//! channel's transactions and writes input reports to the interrupt channel. iOS takes it as a
//! Bluetooth keyboard and pointer; with AssistiveTouch on, the pointer drives the touch screen.
//! `CBPeripheralManager` refuses the HID-over-GATT service, which is why this is the classic
//! profile.
//!
//! The same calls as cmux Remote's Swift `ClassicHIDDevice` (CmuxRemoteComputerUse). CoreBluetooth
//! is loaded at run time (the classes are private and the helper links no Bluetooth framework), so
//! a Mac without them answers `bluetooth_unavailable`. The Bluetooth grant is this process's own
//! (the Screen Sharing helper's, started with responsibility disclaimed), asked once.
//!
//! Every CoreBluetooth call runs on one private dispatch queue, the one its callbacks arrive on.
//! No pairing or connection status handler is installed: their second argument is a status code,
//! not an object, and treating it as one crashed the prototype on the first link change. The
//! first pairing is the person's, in the phone's Bluetooth settings.

use std::ffi::{CStr, c_char, c_void};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use block2::RcBlock;
use objc2::msg_send;
use objc2::rc::{Retained, autoreleasepool};
use objc2::runtime::{AnyClass, AnyObject, Bool};

use super::iphone_bluetooth_link::{describe_error, fd_alive, write_failure};
use crate::iphone_bluetooth::{
    Backend, StartError, WriteError, authorization_gate, control_reply, may_be_phone, should_ask,
};
use crate::iphone_bluetooth_link::{Link, PSM_CONTROL, PSM_INTERRUPT};

const CORE_BLUETOOTH: &CStr = c"/System/Library/Frameworks/CoreBluetooth.framework/CoreBluetooth";
/// The phone accepts the interrupt channel once the control channel is up (the HID profile's
/// order).
const INTERRUPT_AFTER: Duration = Duration::from_millis(200);
/// bluetoothd reports the classic manager powered on a moment after check-in.
const POWER_TRIES: u32 = 40;
const POWER_POLL: Duration = Duration::from_millis(100);

/// CBManagerState.
const STATE_UNSUPPORTED: isize = 2;
const STATE_UNAUTHORIZED: isize = 3;
const STATE_POWERED_OFF: isize = 4;
const STATE_POWERED_ON: isize = 5;

unsafe extern "C" {
    fn dispatch_queue_create(label: *const c_char, attr: *const c_void) -> *mut c_void;
    fn dispatch_sync_f(queue: *mut c_void, context: *mut c_void, work: extern "C" fn(*mut c_void));
    fn dispatch_after_f(
        when: u64,
        queue: *mut c_void,
        context: *mut c_void,
        work: extern "C" fn(*mut c_void),
    );
    fn dispatch_time(when: u64, delta: i64) -> u64;
}

/// An Objective-C object shared with the queue's callbacks. CoreBluetooth's objects are touched on
/// the queue only (`on_queue`, the callbacks); the worker thread only moves them around.
struct Obj(Retained<AnyObject>);
// SAFETY: see the type's comment: every message is sent on the one dispatch queue.
unsafe impl Send for Obj {}
// SAFETY: as above.
unsafe impl Sync for Obj {}

/// The queue CoreBluetooth calls back on, as a raw `dispatch_queue_t` (never released: the device
/// lives as long as the worker).
#[derive(Clone, Copy)]
struct Queue(*mut c_void);
// SAFETY: a dispatch queue is thread-safe.
unsafe impl Send for Queue {}
// SAFETY: as above.
unsafe impl Sync for Queue {}

impl Queue {
    fn new() -> Queue {
        // SAFETY: a serial queue with a static label.
        Queue(unsafe { dispatch_queue_create(c"cmux.iphone.bluetooth".as_ptr(), std::ptr::null()) })
    }

    /// Runs `work` on the queue and returns its result (never called from the queue itself); None
    /// only if the queue did not run it.
    fn sync<R, W: FnOnce() -> R>(&self, work: W) -> Option<R> {
        struct Job<F, R> {
            work: Option<F>,
            result: Option<R>,
        }
        extern "C" fn run<F: FnOnce() -> R, R>(context: *mut c_void) {
            // SAFETY: `context` is the `Job` below, alive until dispatch_sync_f returns.
            let job = unsafe { &mut *context.cast::<Job<F, R>>() };
            if let Some(work) = job.work.take() {
                job.result = Some(autoreleasepool(|_| work()));
            }
        }
        let mut job = Job { work: Some(work), result: None };
        // SAFETY: dispatch_sync_f runs `run` once before it returns.
        unsafe { dispatch_sync_f(self.0, (&raw mut job).cast(), run::<W, R>) };
        job.result
    }

    /// Runs `work` on the queue after `delay`.
    fn after(&self, delay: Duration, work: impl FnOnce() + Send + 'static) {
        extern "C" fn run(context: *mut c_void) {
            // SAFETY: `context` is the box made below, run exactly once.
            let work = unsafe { Box::from_raw(context.cast::<Box<dyn FnOnce() + Send>>()) };
            autoreleasepool(|_| work());
        }
        let boxed: Box<Box<dyn FnOnce() + Send>> = Box::new(Box::new(work));
        let nanos = i64::try_from(delay.as_nanos()).unwrap_or(i64::MAX);
        // SAFETY: DISPATCH_TIME_NOW is 0; the queue runs `run` once with the box.
        unsafe {
            dispatch_after_f(dispatch_time(0, nanos), self.0, Box::into_raw(boxed).cast(), run);
        }
    }
}

#[derive(Default)]
struct State {
    manager: Option<Obj>,
    /// The public central manager that asked macOS for Bluetooth, kept while the prompt is up.
    asker: Option<Obj>,
    /// Every phone this side dialed or listens for, kept alive so CoreBluetooth hands it the
    /// channels the phone opens (a peer it no longer holds gets "No known channel").
    peers: Vec<Obj>,
    /// The current link and its open channels (keyed by [`peer_key`]); the interrupt channel's
    /// socket is written from the worker thread once [`Link::ready`] says both are open.
    link: Link<String, Obj>,
}

/// The Mac's classic Bluetooth HID device.
pub struct MacBluetooth {
    queue: Queue,
    state: Arc<Mutex<State>>,
}

impl MacBluetooth {
    pub fn new() -> Self {
        Self { queue: Queue::new(), state: Arc::new(Mutex::new(State::default())) }
    }
}

impl Default for MacBluetooth {
    fn default() -> Self {
        Self::new()
    }
}

fn lock(state: &Mutex<State>) -> std::sync::MutexGuard<'_, State> {
    state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// CBClassicManager, once CoreBluetooth is loaded.
fn classic_manager_class() -> Option<&'static AnyClass> {
    static LOADED: OnceLock<bool> = OnceLock::new();
    LOADED.get_or_init(|| {
        // SAFETY: dlopen of a system framework path; it stays loaded.
        !unsafe { libc::dlopen(CORE_BLUETOOTH.as_ptr(), libc::RTLD_LAZY) }.is_null()
    });
    AnyClass::get(c"CBClassicManager")
}

/// `+[CBManager authorization]` for this process (macOS 10.15 and later), once CoreBluetooth is
/// loaded; None when the class or the method is missing.
fn authorization() -> Option<isize> {
    let _ = classic_manager_class();
    let class = AnyClass::get(c"CBManager")?;
    // SAFETY: +respondsToSelector: is NSObject's class method.
    let known: bool = unsafe { msg_send![class, respondsToSelector: objc2::sel!(authorization)] };
    // SAFETY: +[CBManager authorization] answers a CBManagerAuthorization (NSInteger).
    known.then(|| unsafe { msg_send![class, authorization] })
}

fn responds(object: &AnyObject, selector: objc2::runtime::Sel) -> bool {
    // SAFETY: -respondsToSelector: is NSObject's.
    unsafe { msg_send![object, respondsToSelector: selector] }
}

fn ns_string(text: &str) -> Option<Retained<AnyObject>> {
    let text = std::ffi::CString::new(text).ok()?;
    let class = AnyClass::get(c"NSString")?;
    // SAFETY: +stringWithUTF8String: copies a NUL-terminated UTF-8 string.
    unsafe { msg_send![class, stringWithUTF8String: text.as_ptr()] }
}

fn ns_data(bytes: &[u8]) -> Option<Retained<AnyObject>> {
    let class = AnyClass::get(c"NSData")?;
    // SAFETY: +dataWithBytes:length: copies the bytes.
    unsafe { msg_send![class, dataWithBytes: bytes.as_ptr().cast::<c_void>(), length: bytes.len()] }
}

fn empty_dictionary() -> Option<Retained<AnyObject>> {
    let class = AnyClass::get(c"NSDictionary")?;
    // SAFETY: +dictionary returns an empty, autoreleased dictionary.
    unsafe { msg_send![class, dictionary] }
}

/// Keeps `object` (a callback's argument, alive for the call).
fn retain(object: *mut AnyObject) -> Option<Obj> {
    // SAFETY: a live object for the duration of the callback; retaining keeps it.
    unsafe { Retained::retain(object) }.map(Obj)
}

impl MacBluetooth {
    /// Asks macOS for Bluetooth once: a public central manager's first use shows the prompt for
    /// this process (the classic manager only preflights). Kept until the worker exits; the
    /// person's answer is read by the next start.
    fn ask(&self) {
        let state = Arc::clone(&self.state);
        let queue = self.queue;
        let _ = self.queue.sync(move || {
            if lock(&state).asker.is_some() {
                return;
            }
            let Some(class) = AnyClass::get(c"CBCentralManager") else { return };
            // SAFETY: -[CBCentralManager initWithDelegate:queue:] takes a nil delegate and a
            // dispatch queue.
            let central: Option<Retained<AnyObject>> = unsafe {
                let allocated: objc2::rc::Allocated<AnyObject> = msg_send![class, alloc];
                let none: *mut AnyObject = std::ptr::null_mut();
                msg_send![allocated, initWithDelegate: none, queue: queue.0.cast::<AnyObject>()]
            };
            lock(&state).asker = central.map(Obj);
        });
    }

    /// Makes the manager on the queue and installs the link callbacks; its state is read later.
    fn make_manager(&self) -> Result<(), StartError> {
        let class = classic_manager_class().ok_or(StartError::Unavailable)?;
        let state = Arc::clone(&self.state);
        let queue = self.queue;
        self.queue
            .sync(move || {
                // SAFETY: -[CBClassicManager initWithQueue:options:] takes a dispatch queue and nil.
                let manager: Option<Retained<AnyObject>> = unsafe {
                    let allocated: objc2::rc::Allocated<AnyObject> = msg_send![class, alloc];
                    let none: *mut AnyObject = std::ptr::null_mut();
                    msg_send![allocated, initWithQueue: queue.0.cast::<AnyObject>(), options: none]
                };
                let manager = manager.ok_or(StartError::Unavailable)?;
                install_manager_callbacks(&manager, &state, queue);
                lock(&state).manager = Some(Obj(manager));
                Ok(())
            })
            .unwrap_or(Err(StartError::Unavailable))
    }

    /// Forgets the manager; the next start makes a new one (a new bluetoothd session).
    fn drop_manager(&self) {
        let state = Arc::clone(&self.state);
        let _ = self.queue.sync(move || {
            // Released after the lock: the manager's blocks lock the state too.
            let old = lock(&state).manager.take();
            drop(old);
        });
    }

    fn manager_state(&self) -> isize {
        let state = Arc::clone(&self.state);
        self.queue
            .sync(move || {
                let guard = lock(&state);
                let Some(manager) = guard.manager.as_ref() else { return 0 };
                // SAFETY: CBManager's -state is an NSInteger.
                unsafe { msg_send![&*manager.0, state] }
            })
            .unwrap_or(0)
    }
}

/// The manager's connect and disconnect callbacks: a phone that connects gets its HID channels
/// opened; a link that drops closes them.
fn install_manager_callbacks(manager: &AnyObject, state: &Arc<Mutex<State>>, queue: Queue) {
    let on_connect = Arc::clone(state);
    let connected = RcBlock::new(move |peer: *mut AnyObject, error: *mut AnyObject| {
        if !error.is_null() {
            eprintln!("cmux iphone use: phone connection failed: {}", describe_error(error));
            return;
        }
        let Some(peer) = retain(peer) else { return };
        let key = attach(&peer.0, &on_connect);
        // Every channel of an earlier link is forgotten before this link's open.
        let (generation, dropped) = {
            let mut guard = lock(&on_connect);
            let dropped = guard.link.peer_connected(key);
            (guard.link.generation(), dropped)
        };
        drop(dropped);
        eprintln!("cmux iphone use: phone connected (link {generation})");
        open_channels(peer, queue, &on_connect, generation);
    });
    let on_disconnect = Arc::clone(state);
    let disconnected = RcBlock::new(move |_peer: *mut AnyObject, _error: *mut AnyObject| {
        // Whichever peer it names (CoreBluetooth sometimes knows none): the link is gone.
        let (had, dropped) = {
            let mut guard = lock(&on_disconnect);
            let had = guard.link.has_peer();
            (had, guard.link.peer_disconnected())
        };
        drop(dropped);
        eprintln!(
            "cmux iphone use: phone disconnected{}",
            if had { "" } else { " (no link was open)" }
        );
    });
    // SAFETY: both setters take a block `void (^)(CBClassicPeer *, NSError *)` and copy it.
    unsafe {
        if responds(manager, objc2::sel!(setConnectCallback:)) {
            let _: () = msg_send![manager, setConnectCallback: &*connected];
        }
        if responds(manager, objc2::sel!(setDisconnectCallback:)) {
            let _: () = msg_send![manager, setDisconnectCallback: &*disconnected];
        }
    }
}

/// How the link names a peer: its address when CoreBluetooth gives one (the same phone reached
/// through two peer objects is one peer), else the object itself. Never logged.
fn peer_key(peer: &AnyObject) -> String {
    address_of(peer).unwrap_or_else(|| format!("{:p}", peer as *const AnyObject))
}

/// Watches `peer`'s L2CAP channels: control gets its transactions answered, interrupt carries the
/// reports. Answers the peer's [`peer_key`].
fn attach(peer: &AnyObject, state: &Arc<Mutex<State>>) -> String {
    let key = peer_key(peer);
    let on_open = Arc::clone(state);
    let owner = key.clone();
    let opened = RcBlock::new(move |channel: *mut AnyObject, error: *mut AnyObject| {
        let channel = retain(channel);
        // SAFETY: CBL2CAPChannel's -PSM is a uint16.
        let psm: Option<u16> =
            channel.as_ref().map(|channel| unsafe { msg_send![&*channel.0, PSM] });
        if !error.is_null() || channel.is_none() {
            let (psm, dropped) = lock(&on_open).link.channel_failed(psm);
            drop((dropped, channel));
            let psm = psm.map_or_else(|| "unknown".to_owned(), |psm| format!("{psm:#04x}"));
            eprintln!(
                "cmux iphone use: HID channel psm {psm} failed to open: {}",
                if error.is_null() { "no channel".to_owned() } else { describe_error(error) }
            );
            return;
        }
        let (Some(channel), Some(psm)) = (channel, psm) else { return };
        // SAFETY: CBL2CAPChannel's private -socketFD is an int.
        let fd: i32 = unsafe { msg_send![&*channel.0, socketFD] };
        let (taken, ready, dropped) = {
            let mut guard = lock(&on_open);
            let (taken, dropped) = guard.link.channel_opened(owner.clone(), psm, fd, channel);
            (taken, guard.link.ready(fd_alive).is_ok(), dropped)
        };
        drop(dropped);
        if !taken {
            eprintln!("cmux iphone use: HID channel psm {psm:#04x} opened unusable, not taken");
            return;
        }
        if psm == PSM_CONTROL {
            answer_control(fd);
        }
        eprintln!(
            "cmux iphone use: HID channel psm {psm:#04x} open{}",
            if ready { "; both channels open" } else { "" }
        );
    });
    let on_close = Arc::clone(state);
    let closed = RcBlock::new(move |channel: *mut AnyObject, _error: *mut AnyObject| {
        let closed = lock(&on_close)
            .link
            .channel_closed(|held| std::ptr::eq(&*held.0, channel.cast_const()));
        if let Some((psm, held)) = closed {
            drop(held);
            eprintln!("cmux iphone use: HID channel psm {psm:#04x} closed");
        }
    });
    // SAFETY: both setters take a block `void (^)(CBL2CAPChannel *, NSError *)` and copy it.
    unsafe {
        if responds(peer, objc2::sel!(setConnectL2CAPCallback:)) {
            let _: () = msg_send![peer, setConnectL2CAPCallback: &*opened];
        }
        if responds(peer, objc2::sel!(setDisconnectL2CAPCallback:)) {
            let _: () = msg_send![peer, setDisconnectL2CAPCallback: &*closed];
        }
    }
    let mut guard = lock(state);
    if !guard.peers.iter().any(|held| std::ptr::eq(&*held.0, peer))
        && let Some(peer) = retain((peer as *const AnyObject).cast_mut())
    {
        guard.peers.push(peer);
    }
    key
}

/// Knows every paired iPhone before it connects, so a phone that connects on its own (the person
/// taps this Mac in its Bluetooth settings) has its channels taken instead of closed ("No known
/// channel on <peer> with psm 17": 2026-12-15, a peer CoreBluetooth was never asked about has no
/// address on this side). The list comes from the manager with an options dictionary (with nil it
/// never reaches bluetoothd), else from the pairing agent; each phone is then retrieved by address,
/// which bluetoothd answers. Only iPhones or peers of unknown model ([`may_be_phone`]). Runs on the
/// queue; returns how many.
fn listen_for_paired_phones(manager: &AnyObject, state: &Arc<Mutex<State>>) -> usize {
    let mut paired = Vec::new();
    if responds(manager, objc2::sel!(retrievePairedPeersWithOptions:))
        && let Some(options) = empty_dictionary()
    {
        // SAFETY: -retrievePairedPeersWithOptions: takes a dictionary and answers an NSArray.
        let list: Option<Retained<AnyObject>> =
            unsafe { msg_send![manager, retrievePairedPeersWithOptions: &*options] };
        paired = array_items(list.as_deref());
    }
    if paired.is_empty() && responds(manager, objc2::sel!(sharedPairingAgent)) {
        // SAFETY: -sharedPairingAgent answers the manager's CBClassicPairingAgent (or nil), whose
        // -retrievePairedPeers answers an NSArray.
        let agent: Option<Retained<AnyObject>> = unsafe { msg_send![manager, sharedPairingAgent] };
        if let Some(agent) = agent.filter(|agent| responds(agent, objc2::sel!(retrievePairedPeers)))
        {
            // SAFETY: as above.
            let list: Option<Retained<AnyObject>> =
                unsafe { msg_send![&*agent, retrievePairedPeers] };
            paired = array_items(list.as_deref());
        }
    }
    let mut count = 0;
    for candidate in paired {
        if !may_be_phone(model_of(&candidate).as_deref()) {
            continue;
        }
        let Some(address) = address_of(&candidate) else { continue };
        let mut peer = candidate;
        if responds(manager, objc2::sel!(retrievePeerWithAddress:))
            && let Some(text) = ns_string(&address)
        {
            // SAFETY: -retrievePeerWithAddress: takes an NSString and answers a CBClassicPeer or nil.
            let found: Option<Retained<AnyObject>> =
                unsafe { msg_send![manager, retrievePeerWithAddress: &*text] };
            if let Some(found) = found {
                peer = found;
            }
        }
        attach(&peer, state);
        count += 1;
    }
    count
}

/// An NSArray's objects.
fn array_items(array: Option<&AnyObject>) -> Vec<Retained<AnyObject>> {
    let Some(array) = array else { return Vec::new() };
    if !responds(array, objc2::sel!(count)) || !responds(array, objc2::sel!(objectAtIndex:)) {
        return Vec::new();
    }
    // SAFETY: NSArray's -count is an NSUInteger and -objectAtIndex: answers the object at an index
    // below it.
    let count: usize = unsafe { msg_send![array, count] };
    (0..count)
        // SAFETY: as above.
        .filter_map(|index| unsafe { msg_send![array, objectAtIndex: index] })
        .collect()
}

/// An NSString as text (nil or not a string: None).
fn ns_text(value: Option<Retained<AnyObject>>) -> Option<String> {
    let value = value?;
    if !responds(&value, objc2::sel!(UTF8String)) {
        return None;
    }
    // SAFETY: -[NSString UTF8String] answers a NUL-terminated buffer alive while the string is.
    let text: *const c_char = unsafe { msg_send![&*value, UTF8String] };
    // SAFETY: as above.
    (!text.is_null()).then(|| unsafe { CStr::from_ptr(text) }.to_string_lossy().into_owned())
}

/// A paired peer's Apple model id (`iPhone17,4`), when CoreBluetooth knows it.
fn model_of(peer: &AnyObject) -> Option<String> {
    if !responds(peer, objc2::sel!(appleModelIdentifier)) {
        return None;
    }
    // SAFETY: CBClassicPeer's -appleModelIdentifier answers an NSString or nil.
    ns_text(unsafe { msg_send![peer, appleModelIdentifier] })
}

/// A peer's Bluetooth address (`14:35:B7:C4:C6:C0`), when it has one.
fn address_of(peer: &AnyObject) -> Option<String> {
    if !responds(peer, objc2::sel!(addressString)) {
        return None;
    }
    // SAFETY: CBClassicPeer's -addressString answers an NSString or nil.
    ns_text(unsafe { msg_send![peer, addressString] }).filter(|address| !address.is_empty())
}

/// Opens control, then interrupt (HID profile order), on link `generation`; the interrupt open is
/// skipped when another link replaced it meanwhile. Runs on the queue.
fn open_channels(peer: Obj, queue: Queue, state: &Arc<Mutex<State>>, generation: u64) {
    open_channel(&peer.0, PSM_CONTROL, state);
    let state = Arc::clone(state);
    queue.after(INTERRUPT_AFTER, move || {
        // The whole `Obj` moves in (it is the Send one), not just its field.
        let peer = peer;
        if lock(&state).link.generation() != generation {
            eprintln!("cmux iphone use: link {generation} replaced before its interrupt channel");
            return;
        }
        open_channel(&peer.0, PSM_INTERRUPT, &state);
    });
}

fn open_channel(peer: &AnyObject, psm: u16, state: &Mutex<State>) {
    if !responds(peer, objc2::sel!(openL2CAPChannel:)) {
        eprintln!("cmux iphone use: HID channel psm {psm:#04x} failed to open: no open call");
        return;
    }
    lock(state).link.open_requested(psm);
    // SAFETY: -[CBClassicPeer openL2CAPChannel:] takes a uint16 PSM.
    let _: () = unsafe { msg_send![peer, openL2CAPChannel: psm] };
}

/// Answers the control channel's HIDP transactions on its own thread until the channel closes.
fn answer_control(fd: i32) {
    let _ = std::thread::Builder::new().name("cmux-cu-hid-control".into()).spawn(move || {
        let mut buffer = [0u8; 512];
        loop {
            // SAFETY: reads into a buffer of the given size from the channel's socket.
            let count = unsafe { libc::read(fd, buffer.as_mut_ptr().cast(), buffer.len()) };
            let Ok(count) = usize::try_from(count) else { return };
            if count == 0 {
                return;
            }
            let reply = control_reply(buffer[0], (count > 1).then(|| buffer[1]));
            if !reply.is_empty() {
                // SAFETY: writes the reply's bytes to the same socket.
                unsafe { libc::write(fd, reply.as_ptr().cast(), reply.len()) };
            }
        }
    });
}

impl Backend for MacBluetooth {
    fn start(&self, record: &[u8]) -> Result<(), StartError> {
        let allowed = authorization();
        if should_ask(allowed) {
            self.ask();
        }
        authorization_gate(allowed)?;
        if lock(&self.state).manager.is_none() {
            self.make_manager()?;
        }
        let mut current = self.manager_state();
        for _ in 0..POWER_TRIES {
            if matches!(
                current,
                STATE_POWERED_ON | STATE_POWERED_OFF | STATE_UNSUPPORTED | STATE_UNAUTHORIZED
            ) {
                break;
            }
            std::thread::sleep(POWER_POLL);
            current = self.manager_state();
        }
        if current != STATE_POWERED_ON {
            // A manager that did not power on keeps the state bluetoothd gave its session (a
            // session opened before the person allowed Bluetooth stays refused, 2026-12-12): the
            // next start opens a new one, so allowing Bluetooth or turning it on needs no restart.
            self.drop_manager();
        }
        match current {
            STATE_POWERED_ON => {}
            STATE_UNAUTHORIZED => return Err(StartError::Unauthorized),
            STATE_POWERED_OFF => return Err(StartError::PoweredOff),
            _ => return Err(StartError::Unavailable),
        }
        let record = record.to_vec();
        let state = Arc::clone(&self.state);
        self.queue
            .sync(move || {
                let guard = lock(&state);
                let Some(manager) = guard.manager.as_ref().map(|held| Obj(held.0.clone())) else {
                    return Err(StartError::Unavailable);
                };
                let manager: &AnyObject = &manager.0;
                let data = ns_data(&record).ok_or(StartError::Refused)?;
                // SAFETY: the classic manager's private setters take a BOOL, -addServiceWithData:
                // an NSData and answers the record's handle (0: refused). The classic manager never
                // runs CBManager's TCC check itself; bluetoothd already did (it refuses an unapproved
                // session), so the client-side flag only gates the messages.
                let handle: u32 = unsafe {
                    if responds(manager, objc2::sel!(setTccApproved:)) {
                        let _: () = msg_send![manager, setTccApproved: Bool::YES];
                    }
                    if !responds(manager, objc2::sel!(addServiceWithData:)) {
                        return Err(StartError::Unavailable);
                    }
                    msg_send![manager, addServiceWithData: &*data]
                };
                if handle == 0 {
                    return Err(StartError::Refused);
                }
                // SAFETY: as above.
                unsafe {
                    if responds(manager, objc2::sel!(setBTConnectable:)) {
                        let _: () = msg_send![manager, setBTConnectable: Bool::YES];
                    }
                }
                drop(guard);
                let listening = listen_for_paired_phones(manager, &state);
                eprintln!(
                    "cmux iphone use: HID record published, handle {handle}; listening for {listening} paired phone(s)"
                );
                Ok(())
            })
            .unwrap_or(Err(StartError::Unavailable))
    }

    fn powered(&self) -> bool {
        self.manager_state() == STATE_POWERED_ON
    }

    fn connect(&self, address: &str) {
        let Some(address) = ns_string(address).map(Obj) else { return };
        let state = Arc::clone(&self.state);
        self.queue.sync(move || {
            let manager = {
                let guard = lock(&state);
                let Some(manager) = guard.manager.as_ref() else { return };
                Obj(manager.0.clone())
            };
            let manager: &AnyObject = &manager.0;
            if !responds(manager, objc2::sel!(retrievePeerWithAddress:)) {
                return;
            }
            // SAFETY: -retrievePeerWithAddress: takes an NSString and answers a CBClassicPeer or
            // nil; -connectPeer:options: takes the peer and a dictionary.
            let peer: Option<Retained<AnyObject>> =
                unsafe { msg_send![manager, retrievePeerWithAddress: &*address.0] };
            let Some(peer) = peer else { return };
            attach(&peer, &state);
            let Some(options) = empty_dictionary() else { return };
            // SAFETY: as above.
            unsafe {
                if responds(manager, objc2::sel!(connectPeer:options:)) {
                    let _: () = msg_send![manager, connectPeer: &*peer, options: &*options];
                }
            }
        });
    }

    fn is_connected(&self) -> bool {
        lock(&self.state).link.ready(fd_alive).is_ok()
    }

    fn write(&self, report: &[u8]) -> Result<(), WriteError> {
        let ready = lock(&self.state).link.ready(fd_alive);
        let fd = ready.map_err(|why| {
            eprintln!("cmux iphone use: report refused: {why}");
            WriteError::NotConnected
        })?;
        // SAFETY: writes the report's bytes to the interrupt channel's socket, which the held
        // channel keeps open.
        let written = unsafe { libc::write(fd, report.as_ptr().cast(), report.len()) };
        if usize::try_from(written).ok() == Some(report.len()) {
            Ok(())
        } else {
            Err(write_failure(std::io::Error::last_os_error()))
        }
    }
}
