//! One app's QuickJS VM with the runtime ABI (`js/ABI.md`) implemented natively.
//!
//! The VM is untrusted. It sees only `__cmuxAppNative`; every native call is
//! turned into a [`FromHost`] message in an outbox that the caller drains and
//! forwards to the supervisor, which checks scopes and grants per call.
//! Limits apply per VM: the counting allocator refuses allocations past the
//! memory limit, the interrupt handler stops an entry point past its
//! deadline, the CPU window stops an app that keeps the VM busy across entries
//! ([`CpuBudget`]), and the pending-call cap rejects calls beyond it. Hitting
//! the memory, interrupt or CPU limit kills this VM only ([`AppVm::dead`]);
//! other VMs in the same process keep running.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::mem::ManuallyDrop;
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use rquickjs::allocator::{Allocator, RustAllocator};
use rquickjs::{CatchResultExt, Context, Ctx, Function, Object, Runtime};
use serde_json::{Value, json};

use crate::protocol::{AppInfo, FatalReason, FromHost};

mod streams;

/// The engine-neutral runtime, built from `js/src` by `js/build.ts`.
pub static RUNTIME_JS: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../js/dist/cmux-app-runtime.js"));

/// Longest log message kept; longer ones are cut.
const MAX_LOG_CHARS: usize = 4096;
/// Bytes of messages one entry point may produce; more kills the VM (the
/// outbox lives outside the counted engine heap).
const MAX_OUTBOX_BYTES: usize = 8 * 1024 * 1024;
/// What one call refused by the pending cap charges to the outbox budget (its id and the
/// `app.limit` answer it is owed).
const REFUSED_CALL_BYTES: usize = 64;
/// Armed timers and live subscriptions per VM; more kills the VM.
const MAX_TIMERS: usize = 256;
const MAX_SUBSCRIPTIONS: usize = 256;
/// One-shot timers fire no sooner than this, so a self-rearming timer cannot
/// spin the host.
const MIN_TIMER: Duration = Duration::from_millis(50);
/// Repeating timers, and a one-shot armed while a timer fires (a chain of one-shots, the
/// `after` loop), fire no sooner than this: no timer path runs faster than once a second
/// (extensions DESIGN.md section 5, "Timers").
const SLOW_TIMER: Duration = Duration::from_secs(1);

/// Per-VM limits (plans/cmux-next/app-platform.md section 13.1).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    pub memory_bytes: usize,
    pub entry_deadline: Duration,
    pub max_pending_calls: usize,
    /// VM time allowed over a sliding window; `None` for no window.
    pub cpu: Option<CpuBudget>,
}

/// At most `budget` of VM time in any `window` (leo-workspace design/app-store.md, "CPU-over-time
/// budget"). The per-entry deadline alone lets an app run 249 ms every 50 ms; with this, each
/// entry's interrupt deadline is the smaller of the entry deadline and what the window has left,
/// so the window is overrun by at most the interrupt handler's granularity.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CpuBudget {
    pub budget: Duration,
    pub window: Duration,
}

impl Default for CpuBudget {
    /// 2 s in any 10 s: 20% of one core.
    fn default() -> Self {
        Self { budget: Duration::from_secs(2), window: Duration::from_secs(10) }
    }
}

impl Limits {
    /// The script profile (`--profile script`): a script session holds the
    /// REPL cell host and runs user code steps longer than an app's handlers.
    pub fn script() -> Self {
        Self {
            memory_bytes: crate::protocol::SCRIPT_MEMORY_BYTES,
            entry_deadline: Duration::from_millis(crate::protocol::SCRIPT_STEP_MS),
            max_pending_calls: 64,
            // A script cell runs the person's own code; its wall time is the caller's timeout.
            cpu: None,
        }
    }
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            memory_bytes: 32 * 1024 * 1024,
            entry_deadline: Duration::from_millis(250),
            max_pending_calls: 64,
            cpu: Some(CpuBudget::default()),
        }
    }
}

/// Everything `__cmuxAppInit` needs plus the app's main script.
#[derive(Debug, Clone, PartialEq)]
pub struct InitParams {
    pub app: AppInfo,
    pub settings: Value,
    pub api_version: String,
    /// Ops the grant allows; `None` skips the runtime's local filter.
    pub ops: Option<Vec<String>>,
    /// Every op this cmux knows; `None` skips the runtime's local filter.
    pub known_ops: Option<Vec<String>>,
    pub locale: Option<String>,
    pub strings: Value,
    pub main: String,
    /// The script's file name, so an error names `main.js:2:12`; `None`
    /// keeps QuickJS's `eval_script`.
    pub main_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VmError {
    /// The VM is dead (limit or engine failure); drop it.
    Fatal { reason: FatalReason, entry: String },
    /// The app's main script or init failed; the VM never became usable.
    Init(String),
}

struct Timer {
    due: Instant,
    repeat: Option<Duration>,
}

#[derive(Default)]
struct Shared {
    outbox: Vec<FromHost>,
    next_sub: u64,
    next_timer: u64,
    timers: BTreeMap<u64, Timer>,
    /// A timer entry is running: a one-shot armed now is a chained one and gets [`SLOW_TIMER`].
    in_timer: bool,
    pending_calls: BTreeSet<u64>,
    /// Calls refused by the pending-call cap; answered after the entry.
    overflow: Vec<u64>,
    max_pending_calls: usize,
    subscriptions: BTreeSet<u64>,
    /// Live watches of the daemon's signals cache (`watch`), under the same cap.
    watches: BTreeSet<u64>,
    /// Open streams (`openStream`, [`streams`]), under the same cap.
    streams: BTreeSet<u64>,
    outbox_bytes: usize,
    /// The VM produced more messages, timers or subscriptions than allowed.
    flooded: bool,
    /// [`Gate::stopping`], set with `flooded`.
    stopping: Arc<AtomicBool>,
}

impl Shared {
    fn flood(&mut self) {
        self.flooded = true;
        self.stopping.store(true, Ordering::Relaxed);
    }

    fn push(&mut self, message: FromHost, bytes: usize) {
        self.outbox_bytes = self.outbox_bytes.saturating_add(bytes);
        if self.outbox_bytes > MAX_OUTBOX_BYTES {
            self.flood();
            return;
        }
        self.outbox.push(message);
    }

    fn log(&mut self, level: &str, message: &str) {
        let truncated = if message.len() <= MAX_LOG_CHARS {
            message
        } else {
            match message.char_indices().nth(MAX_LOG_CHARS) {
                Some((idx, _)) => message.get(..idx).unwrap_or(message),
                None => message,
            }
        };
        let message = truncated.to_owned();
        let bytes = message.len();
        self.push(FromHost::Log { level: level.to_string(), message }, bytes);
    }
}

/// Slots a CPU window is kept in; usage is charged to slots, so the window counts at most one
/// slot (window / SLOTS) more of the past than it must, never less.
const CPU_SLOTS: u64 = 100;

/// VM time per slot of the window, as a ring of `CPU_SLOTS + 1` slots: the current, partial slot
/// and the `CPU_SLOTS` before it always cover at least the whole window.
struct CpuWindow {
    budget: u64,
    slot: u64,
    /// Per ring position: the absolute slot it holds and the nanoseconds charged to it.
    ring: Vec<(u64, u64)>,
}

impl CpuWindow {
    fn new(cpu: CpuBudget) -> Self {
        let window = (cpu.window.as_nanos().min(u128::from(u64::MAX)) as u64).max(CPU_SLOTS);
        Self {
            budget: cpu.budget.as_nanos().min(u128::from(u64::MAX)) as u64,
            // Rounded up, so the ring never covers less than the window.
            slot: window.div_ceil(CPU_SLOTS),
            ring: vec![(u64::MAX, 0); CPU_SLOTS as usize + 1],
        }
    }

    /// Charges VM time from `start` to `end` (nanoseconds on the VM clock) to the slots it covers.
    /// Only the last ring's span of a longer entry is kept: the rest is older than the window.
    fn charge(&mut self, start: u64, end: u64) {
        let mut at = start.max(end.saturating_sub(self.slot.saturating_mul(CPU_SLOTS + 1)));
        while at < end {
            let slot = at / self.slot;
            let until = end.min(slot.saturating_add(1).saturating_mul(self.slot));
            if let Some(entry) = self.ring.get_mut((slot % (CPU_SLOTS + 1)) as usize) {
                if entry.0 != slot {
                    *entry = (slot, 0);
                }
                entry.1 = entry.1.saturating_add(until - at);
            }
            at = until;
        }
    }

    /// VM time the window has left at `now`.
    fn remaining(&self, now: u64) -> u64 {
        let current = now / self.slot;
        let oldest = current.saturating_sub(CPU_SLOTS);
        let used = self
            .ring
            .iter()
            .filter(|(slot, _)| *slot != u64::MAX && *slot >= oldest && *slot <= current)
            .fold(0u64, |sum, (_, nanos)| sum.saturating_add(*nanos));
        self.budget.saturating_sub(used)
    }
}

/// What the interrupt handler, the allocator and the native functions share to stop a VM.
///
/// The engine polls the interrupt handler once per few thousand calls and loop iterations, so
/// a step that costs milliseconds (a native call copying a large string, a large allocation)
/// runs unseen between polls. Native functions and large allocations ask [`Gate::stopped`]
/// themselves; once any limit is hit (the deadline, memory, the outbox) the VM is `stopping`:
/// the handler interrupts at every poll, native functions return before they read their
/// arguments, and large allocations fail, so every step is cheap until the next poll.
#[derive(Clone)]
struct Gate {
    base: Instant,
    skipped: Arc<AtomicU64>,
    /// VM-clock nanoseconds at which the running entry is interrupted; 0 = none.
    deadline: Arc<AtomicU64>,
    interrupted: Arc<AtomicBool>,
    stopping: Arc<AtomicBool>,
}

impl Gate {
    /// True once the VM must stop: a limit was hit, or the running entry is past its deadline.
    fn stopped(&self) -> bool {
        if self.stopping.load(Ordering::Relaxed) {
            return true;
        }
        let due = self.deadline.load(Ordering::Relaxed);
        // `>=`: a clock saturated at its end still reaches a deadline saturated there.
        if due != 0 && clock(self.base, &self.skipped) >= due {
            self.interrupted.store(true, Ordering::Relaxed);
            self.stopping.store(true, Ordering::Relaxed);
            return true;
        }
        false
    }
}

/// Growth at or past this size asks the [`Gate`] first. One engine step can fill megabytes
/// (`"x".repeat(1 << 23)`) and the engine polls the interrupt handler only once per few thousand
/// steps, so the allocator is where such steps meet the deadline.
const LARGE_ALLOC_BYTES: usize = 64 * 1024;

/// Counts every byte the VM holds and refuses to grow past the limit.
struct CountingAllocator {
    inner: RustAllocator,
    used: Arc<AtomicUsize>,
    limit: usize,
    exceeded: Arc<AtomicBool>,
    /// A stopping VM is refused every large allocation.
    gate: Gate,
}

impl CountingAllocator {
    fn admit(&self, current: usize, grow_to: usize) -> bool {
        // Refused without marking memory exceeded: the VM stops for its deadline or another limit.
        if grow_to.saturating_sub(current) >= LARGE_ALLOC_BYTES && self.gate.stopped() {
            return false;
        }
        let used = self.used.load(Ordering::Relaxed);
        if used.saturating_sub(current).saturating_add(grow_to) > self.limit {
            self.exceeded.store(true, Ordering::Relaxed);
            self.gate.stopping.store(true, Ordering::Relaxed);
            return false;
        }
        true
    }
}

// SAFETY: every pointer handed out comes from `RustAllocator`, which meets
// the trait's alignment and size rules; this wrapper only refuses requests
// (returns null) and keeps a byte count from `RustAllocator::usable_size`.
unsafe impl Allocator for CountingAllocator {
    fn alloc(&mut self, size: usize) -> *mut u8 {
        if !self.admit(0, size) {
            return std::ptr::null_mut();
        }
        let ptr = self.inner.alloc(size);
        if !ptr.is_null() {
            // SAFETY: `ptr` was just returned by `inner`.
            let got = unsafe { RustAllocator::usable_size(ptr) };
            self.used.fetch_add(got, Ordering::Relaxed);
        }
        ptr
    }

    fn calloc(&mut self, count: usize, size: usize) -> *mut u8 {
        let Some(total) = count.checked_mul(size) else { return std::ptr::null_mut() };
        if !self.admit(0, total) {
            return std::ptr::null_mut();
        }
        let ptr = self.inner.calloc(count, size);
        if !ptr.is_null() {
            // SAFETY: `ptr` was just returned by `inner`.
            let got = unsafe { RustAllocator::usable_size(ptr) };
            self.used.fetch_add(got, Ordering::Relaxed);
        }
        ptr
    }

    unsafe fn dealloc(&mut self, ptr: *mut u8) {
        if ptr.is_null() {
            return;
        }
        // SAFETY: the caller guarantees `ptr` came from this allocator, so from `inner`.
        let size = unsafe { RustAllocator::usable_size(ptr) };
        self.used.fetch_sub(size, Ordering::Relaxed);
        // SAFETY: as above.
        unsafe { self.inner.dealloc(ptr) };
    }

    unsafe fn realloc(&mut self, ptr: *mut u8, new_size: usize) -> *mut u8 {
        if ptr.is_null() {
            return self.alloc(new_size);
        }
        // SAFETY: the caller guarantees `ptr` came from this allocator.
        let old = unsafe { RustAllocator::usable_size(ptr) };
        if new_size > old && !self.admit(old, new_size) {
            return std::ptr::null_mut();
        }
        // SAFETY: as above.
        let out = unsafe { self.inner.realloc(ptr, new_size) };
        if !out.is_null() {
            // SAFETY: `out` was just returned by `inner`.
            let got = unsafe { RustAllocator::usable_size(out) };
            self.used.fetch_sub(old, Ordering::Relaxed);
            self.used.fetch_add(got, Ordering::Relaxed);
        }
        out
    }

    unsafe fn usable_size(ptr: *mut u8) -> usize
    where
        Self: Sized,
    {
        // SAFETY: forwarded; the caller guarantees `ptr` came from this allocator.
        unsafe { RustAllocator::usable_size(ptr) }
    }
}

/// One app's VM.
///
/// The engine is freed on drop only while no limit ever stopped it: see [`AppVm::engine_poisoned`].
pub struct AppVm {
    // Dropped by hand in `Drop`, the context before the runtime.
    context: ManuallyDrop<Context>,
    runtime: ManuallyDrop<Runtime>,
    shared: Rc<RefCell<Shared>>,
    /// The VM clock (`base`, plus `skipped`: nanoseconds it is ahead of `base.elapsed()`,
    /// [`AppVm::advance_clock`]), the entry deadline and the stop flags.
    gate: Gate,
    cpu: Option<CpuWindow>,
    /// The running entry's deadline is the CPU window's remainder, not the entry deadline.
    window_bound: bool,
    memory_exceeded: Arc<AtomicBool>,
    memory_used: Arc<AtomicUsize>,
    limits: Limits,
    dead: Option<FatalReason>,
}

impl AppVm {
    /// Creates the VM and evaluates the runtime. Fails only when the engine
    /// cannot start (or the runtime does not fit the memory limit).
    pub fn new(limits: Limits) -> Result<Self, String> {
        let memory_used = Arc::new(AtomicUsize::new(0));
        let memory_exceeded = Arc::new(AtomicBool::new(false));
        let gate = Gate {
            base: Instant::now(),
            skipped: Arc::new(AtomicU64::new(0)),
            deadline: Arc::new(AtomicU64::new(0)),
            interrupted: Arc::new(AtomicBool::new(false)),
            stopping: Arc::new(AtomicBool::new(false)),
        };
        let runtime = Runtime::new_with_alloc(CountingAllocator {
            inner: RustAllocator,
            used: memory_used.clone(),
            limit: limits.memory_bytes,
            exceeded: memory_exceeded.clone(),
            gate: gate.clone(),
        })
        .map_err(|e| format!("engine: {e}"))?;
        {
            let gate = gate.clone();
            runtime.set_interrupt_handler(Some(Box::new(move || gate.stopped())));
        }
        let context = Context::full(&runtime).map_err(|e| format!("engine: {e}"))?;
        let shared = Rc::new(RefCell::new(Shared {
            next_sub: 1,
            next_timer: 1,
            max_pending_calls: limits.max_pending_calls,
            stopping: gate.stopping.clone(),
            ..Shared::default()
        }));
        let mut vm = Self {
            context: ManuallyDrop::new(context),
            runtime: ManuallyDrop::new(runtime),
            shared,
            gate,
            cpu: limits.cpu.map(CpuWindow::new),
            window_bound: false,
            memory_exceeded,
            memory_used,
            limits,
            dead: None,
        };
        let (shared, gate) = (vm.shared.clone(), vm.gate.clone());
        vm.enter("runtime", move |ctx| {
            install_native(ctx, &shared, &gate)?;
            ctx.eval::<(), _>(RUNTIME_JS.get())
        })
        .map_err(|e| format!("{e:?}"))?
        .map_err(|e| format!("runtime: {e}"))?;
        Ok(vm)
    }

    /// Calls `__cmuxAppInit`, then evaluates the app's main script: the app's
    /// identity, settings (the manifest defaults under the person's values), the ops
    /// it may call, locale and strings are set before its first line runs, so a
    /// top-level `cmux.app.settings()` reads them, as a render does.
    pub fn init(&mut self, params: InitParams) -> Result<(), VmError> {
        self.init_with_state(params, None)
    }

    /// [`Self::init`] with the values a previous host kept (`cmux.state`):
    /// `init.state` seeds them. A value over the caps
    /// ([`crate::protocol::kept_state_refusal`]) is dropped with a log line.
    pub fn init_with_state(
        &mut self,
        params: InitParams,
        state: Option<Value>,
    ) -> Result<(), VmError> {
        let state = state.filter(|values| {
            let bytes = crate::particles::compact_json_len(values);
            match crate::protocol::kept_state_refusal(values, bytes) {
                Some(why) => {
                    self.shared.borrow_mut().log("warn", &why);
                    false
                }
                None => true,
            }
        });
        let main = params.main;
        let mut options = rquickjs::context::EvalOptions::default();
        options.filename = params.main_name;
        let init = json!({
            "app": params.app,
            "settings": params.settings,
            "apiVersion": params.api_version,
            "ops": params.ops,
            "knownOps": params.known_ops,
            "locale": params.locale.unwrap_or_else(|| "en".to_string()),
            "strings": if params.strings.is_object() { params.strings } else { json!({}) },
            "state": state.unwrap_or_else(|| json!({})),
        })
        .to_string();
        match self
            .enter("init", move |ctx| call_global::<_, String>(ctx, "__cmuxAppInit", (init,)))?
        {
            Ok(result) if result.is_empty() => {}
            Ok(result) => return Err(VmError::Init(result)),
            Err(error) => return Err(VmError::Init(error)),
        }
        if let Err(error) =
            self.enter("main", move |ctx| ctx.eval_with_options::<(), _>(main, options))?
        {
            return Err(VmError::Init(format!("main: {error}")));
        }
        Ok(())
    }

    /// Mounts an export; `Ok(None)` when it rendered, `Ok(Some(message))` when the app refused.
    pub fn mount(
        &mut self,
        mount: &str,
        export: &str,
        ctx_json: &Value,
    ) -> Result<Option<String>, VmError> {
        let ctx_str = ctx_json.to_string();
        let result = self.enter("mount", move |ctx| {
            call_global::<_, String>(ctx, "__cmuxAppMount", (mount, export, ctx_str))
        })?;
        Ok(match result {
            Ok(message) if message.is_empty() => None,
            Ok(message) => Some(message),
            Err(error) => Some(error),
        })
    }

    pub fn unmount(&mut self, mount: &str) -> Result<(), VmError> {
        self.entry_unit("unmount", move |ctx| {
            call_global::<_, ()>(ctx, "__cmuxAppUnmount", (mount,))
        })
    }

    pub fn dispatch(
        &mut self,
        mount: &str,
        node: &str,
        event: &str,
        payload: &Value,
    ) -> Result<(), VmError> {
        let payload_str = payload.to_string();
        self.entry_unit("dispatch", move |ctx| {
            call_global::<_, ()>(ctx, "__cmuxAppDispatch", (mount, node, event, payload_str))
        })
    }

    /// A widget mount's host-owned tick: sets its `now()` clock to `now_ms`.
    pub fn tick(&mut self, mount: &str, now_ms: u64) -> Result<(), VmError> {
        self.entry_unit("tick", move |ctx| {
            call_global::<_, ()>(ctx, "__cmuxAppTick", (mount, now_ms as f64))
        })
    }

    /// Answers one `call`. Unknown callback ids are ignored.
    pub fn resolve(&mut self, cb: u64, ok: bool, body: &Value) -> Result<(), VmError> {
        if !self.shared.borrow_mut().pending_calls.remove(&cb) {
            return Ok(());
        }
        let args = (cb as f64, ok, body.to_string());
        self.entry_unit("resolve", move |ctx| call_global::<_, ()>(ctx, "__cmuxAppResolve", args))
    }

    pub fn event(&mut self, sub: u64, body: &Value) -> Result<(), VmError> {
        let item = streams::before_event(&mut self.shared.borrow_mut(), sub, body);
        let args = (sub as f64, body.to_string());
        let outcome =
            self.entry_unit("event", move |ctx| call_global::<_, ()>(ctx, "__cmuxAppEvent", args));
        if item && outcome.is_ok() {
            streams::after_item(&mut self.shared.borrow_mut(), sub);
        }
        outcome
    }

    /// A daemon signals cache state for watch `watch` (`__cmuxAppWatch`).
    pub fn watch_state(&mut self, watch: u64, state: &Value) -> Result<(), VmError> {
        if !self.shared.borrow().watches.contains(&watch) {
            return Ok(());
        }
        let args = (watch as f64, state.to_string());
        self.entry_unit("watch", move |ctx| call_global::<_, ()>(ctx, "__cmuxAppWatch", args))
    }

    pub fn set_settings(&mut self, values: &Value) -> Result<(), VmError> {
        let args = (values.to_string(),);
        self.entry_unit("settings", move |ctx| {
            call_global::<_, ()>(ctx, "__cmuxAppSetSettings", args)
        })
    }

    /// Runs a command export; the answer arrives as [`FromHost::Done`].
    /// `gesture` is the token of the user invocation, if there was one.
    pub fn run_command(
        &mut self,
        cb: u64,
        export: &str,
        args: &Value,
        gesture: Option<&str>,
    ) -> Result<(), VmError> {
        // The runtime takes the invocation context as JSON (`{gesture?}`).
        let ctx_json = gesture_context_json(gesture);
        let args_json = args.to_string();
        self.entry_unit("command", move |ctx| {
            call_global::<_, ()>(
                ctx,
                "__cmuxAppRunCommand",
                (export, args_json, cb as f64, ctx_json),
            )
        })
    }

    /// True when at least one timer is currently armed.
    #[inline]
    pub fn has_timers(&self) -> bool {
        !self.shared.borrow().timers.is_empty()
    }

    /// The earliest timer due time, if any timer is armed.
    pub fn next_timer_due(&self) -> Option<Instant> {
        self.shared.borrow().timers.values().map(|t| t.due).min()
    }

    /// Fires every timer due at `now` (repeating ones are re-armed first).
    pub fn fire_due_timers(&mut self, now: Instant) -> Result<(), VmError> {
        let mut due: Vec<u64> = Vec::new();
        {
            let mut shared = self.shared.borrow_mut();
            if shared.timers.is_empty() {
                return Ok(());
            }
            shared.timers.retain(|&id, timer| {
                if timer.due <= now {
                    due.push(id);
                    if let Some(every) = timer.repeat {
                        timer.due = now.checked_add(every).unwrap_or(now);
                        true
                    } else {
                        false
                    }
                } else {
                    true
                }
            });
        }
        for id in due {
            self.shared.borrow_mut().in_timer = true;
            let fired = self.entry_unit("timer", move |ctx| {
                call_global::<_, ()>(ctx, "__cmuxAppTimer", (id as f64,))
            });
            self.shared.borrow_mut().in_timer = false;
            fired?;
        }
        Ok(())
    }

    /// Messages produced since the last call, in order.
    pub fn take_outbox(&mut self) -> Vec<FromHost> {
        let mut shared = self.shared.borrow_mut();
        shared.outbox_bytes = 0;
        std::mem::take(&mut shared.outbox)
    }

    /// Calls forwarded and not answered yet.
    pub fn pending_calls(&self) -> usize {
        self.shared.borrow().pending_calls.len()
    }

    pub fn memory_used(&self) -> usize {
        self.memory_used.load(Ordering::Relaxed)
    }

    pub fn limits(&self) -> Limits {
        self.limits
    }

    /// Moves the VM clock forward by `by`, as if the VM had idled that long (tests drive the CPU
    /// window with it instead of sleeping). Never rewinds; entry deadlines move with the clock.
    pub fn advance_clock(&mut self, by: Duration) {
        let by = by.as_nanos().min(u128::from(u64::MAX)) as u64;
        let _ = self
            .gate
            .skipped
            .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |s| Some(s.saturating_add(by)));
    }

    /// Why the VM died, if it did. A dead VM refuses every entry.
    pub fn dead(&self) -> Option<FatalReason> {
        self.dead
    }

    /// True once a limit (the deadline, memory, the outbox) stopped the engine, possibly in the
    /// middle of a builtin. QuickJS's error paths there are not all sound: an interrupt inside
    /// `Array.prototype.find` frees the element it already freed (fixed upstream in quickjs-ng
    /// e22ce4de4, after the release rquickjs ships), so the heap can hold an object that
    /// is referenced more times than it is counted. Freeing that runtime walks the heap and
    /// aborts the process (`gc_decref_child: JS_REF_COUNT(p) > 0`, cmuxterm-hq#15405), or
    /// reads freed memory with assertions off. Such an engine is never freed: [`Drop`]
    /// leaks it, bounded by the VM's memory limit.
    pub fn engine_poisoned(&self) -> bool {
        self.gate.stopping.load(Ordering::Relaxed)
    }

    /// Ends the VM without freeing its engine, for a process about to exit: the OS takes the
    /// memory back, and no engine bug can abort the exit (cmuxterm-hq#15405).
    pub fn leak(self) {
        std::mem::forget(self);
    }

    /// Evaluates source in the VM (tests and diagnostics); returns its JSON.
    pub fn eval_json(&mut self, source: &str) -> Result<Result<Value, String>, VmError> {
        let source = format!("JSON.stringify(({source}))");
        self.enter("eval", move |ctx| ctx.eval::<Option<String>, _>(source)).map(|r| {
            r.map(|s| s.and_then(|s| serde_json::from_str(&s).ok()).unwrap_or(Value::Null))
        })
    }

    fn entry_unit<F>(&mut self, name: &str, f: F) -> Result<(), VmError>
    where
        F: for<'js> FnOnce(&Ctx<'js>) -> rquickjs::Result<()>,
    {
        if let Err(error) = self.enter(name, f)? {
            self.shared.borrow_mut().log("error", &format!("{name}: {error}"));
        }
        Ok(())
    }

    /// Runs one entry point under the deadline, drains the job queue, answers
    /// calls refused by the pending cap, flushes the runtime, charges its time
    /// to the CPU window, and checks the limits. The deadline is the entry
    /// deadline or, when sooner, what the CPU window has left; an entry with
    /// nothing left does not run. The outer error is fatal; the inner one is a
    /// script error.
    fn enter<R, F>(&mut self, name: &str, f: F) -> Result<Result<R, String>, VmError>
    where
        F: for<'js> FnOnce(&Ctx<'js>) -> rquickjs::Result<R>,
    {
        if let Some(reason) = self.dead {
            return Err(VmError::Fatal { reason, entry: name.to_string() });
        }
        let start = self.now();
        let mut allowed = self.limits.entry_deadline.as_nanos().min(u128::from(u64::MAX)) as u64;
        self.window_bound = false;
        if let Some(left) = self.cpu.as_ref().map(|cpu| cpu.remaining(start)) {
            if left == 0 {
                return Err(self.die(FatalReason::CpuBudget, name));
            }
            // A tie goes to the window: an interrupt at that deadline used the window up.
            if left <= allowed {
                (allowed, self.window_bound) = (left, true);
            }
        }
        self.gate.deadline.store(start.saturating_add(allowed).max(1), Ordering::Relaxed);
        let result = self.context.with(|ctx| f(&ctx).catch(&ctx).map_err(|e| e.to_string()));
        self.settle();
        self.gate.deadline.store(0, Ordering::Relaxed);
        let end = self.now();
        if let Some(cpu) = self.cpu.as_mut() {
            cpu.charge(start, end);
        }
        self.check_limits(name)?;
        Ok(result)
    }

    fn now(&self) -> u64 {
        clock(self.gate.base, &self.gate.skipped)
    }

    fn settle(&mut self) {
        loop {
            self.drain_jobs();
            let overflow = std::mem::take(&mut self.shared.borrow_mut().overflow);
            if overflow.is_empty() {
                break;
            }
            for cb in overflow {
                // The deadline stays armed while refused calls are answered; past it (or any
                // other limit) the rest go unanswered, since the VM dies at the end of the entry.
                if self.limit_hit() {
                    return;
                }
                const APP_LIMIT_BODY: &str =
                    r#"{"code":"app.limit","message":"too many pending calls","retryable":true}"#;
                let outcome = self.context.with(|ctx| {
                    call_global::<_, ()>(
                        &ctx,
                        "__cmuxAppResolve",
                        (cb as f64, false, APP_LIMIT_BODY),
                    )
                    .catch(&ctx)
                    .map_err(|e| e.to_string())
                });
                if let Err(error) = outcome {
                    self.shared.borrow_mut().log("error", &format!("resolve: {error}"));
                }
            }
            if self.limit_hit() {
                return;
            }
        }
        if self.limit_hit() {
            return;
        }
        let flushed = self.context.with(|ctx| {
            call_global::<_, ()>(&ctx, "__cmuxAppFlush", ()).catch(&ctx).map_err(|e| e.to_string())
        });
        if let Err(error) = flushed {
            self.shared.borrow_mut().log("error", &format!("flush: {error}"));
        }
        self.drain_jobs();
    }

    fn drain_jobs(&mut self) {
        loop {
            if self.limit_hit() {
                return;
            }
            match self.runtime.execute_pending_job() {
                Ok(true) => {}
                Ok(false) => return,
                Err(error) => self.shared.borrow_mut().log("error", &format!("job: {error}")),
            }
        }
    }

    fn limit_hit(&self) -> bool {
        self.gate.interrupted.load(Ordering::Relaxed)
            || self.memory_exceeded.load(Ordering::Relaxed)
            || self.shared.borrow().flooded
    }

    fn check_limits(&mut self, entry: &str) -> Result<(), VmError> {
        let reason = if self.memory_exceeded.load(Ordering::Relaxed) || self.shared.borrow().flooded
        {
            FatalReason::Memory
        } else if self.gate.interrupted.load(Ordering::Relaxed) {
            if self.window_bound { FatalReason::CpuBudget } else { FatalReason::Interrupt }
        } else {
            return Ok(());
        };
        Err(self.die(reason, entry))
    }

    fn die(&mut self, reason: FatalReason, entry: &str) -> VmError {
        self.dead = Some(reason);
        self.shared.borrow_mut().outbox.push(FromHost::Fatal { reason, entry: entry.to_string() });
        VmError::Fatal { reason, entry: entry.to_string() }
    }
}

impl Drop for AppVm {
    fn drop(&mut self) {
        if self.engine_poisoned() {
            // Leaked: see `engine_poisoned`.
            return;
        }
        // SAFETY: each field is dropped once, here, and `self` is not used afterwards; the
        // context goes before the runtime it belongs to.
        unsafe {
            ManuallyDrop::drop(&mut self.context);
            ManuallyDrop::drop(&mut self.runtime);
        }
    }
}

/// The VM clock: nanoseconds since `base`, plus any time skipped by [`AppVm::advance_clock`].
fn clock(base: Instant, skipped: &AtomicU64) -> u64 {
    (base.elapsed().as_nanos().min(u128::from(u64::MAX)) as u64)
        .saturating_add(skipped.load(Ordering::Relaxed))
}

fn call_global<'js, A, R>(ctx: &Ctx<'js>, name: &str, args: A) -> rquickjs::Result<R>
where
    A: rquickjs::function::IntoArgs<'js>,
    R: rquickjs::FromJs<'js>,
{
    let f: Function = ctx.globals().get(name)?;
    f.call(args)
}

fn parse(json: &str) -> Value {
    serde_json::from_str(json).unwrap_or(Value::Null)
}

/// A string argument of a native function, read only after the [`Gate`] check: a stopping VM's
/// call returns before it pays for copying a large string.
fn text(value: &rquickjs::Value<'_>) -> rquickjs::Result<String> {
    value.get::<String>()
}

fn install_native<'js>(
    ctx: &Ctx<'js>,
    shared: &Rc<RefCell<Shared>>,
    gate: &Gate,
) -> rquickjs::Result<()> {
    use rquickjs::Value as V;
    let native = Object::new(ctx.clone())?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "call",
        Function::new(
            ctx.clone(),
            move |name: V<'js>, params: V<'js>, options: V<'js>, cb: f64| -> rquickjs::Result<()> {
                if g.stopped() {
                    return Ok(());
                }
                let (name, params, options) = (text(&name)?, text(&params)?, text(&options)?);
                let cb = cb as u64;
                let mut shared = s.borrow_mut();
                // A repeated id (app code calling the native function itself)
                // never counts twice toward the cap or reaches the supervisor.
                if shared.pending_calls.contains(&cb) {
                    return Ok(());
                }
                if shared.pending_calls.len() >= shared.max_pending_calls {
                    // Refused ids live outside the engine heap until the entry ends; they count
                    // toward the outbox budget so a flood of them floods the VM.
                    shared.outbox_bytes = shared.outbox_bytes.saturating_add(REFUSED_CALL_BYTES);
                    if shared.outbox_bytes > MAX_OUTBOX_BYTES {
                        shared.flood();
                        return Ok(());
                    }
                    shared.overflow.push(cb);
                    return Ok(());
                }
                shared.pending_calls.insert(cb);
                let bytes = name.len() + params.len() + options.len();
                shared.push(
                    FromHost::Call { cb, name, params: parse(&params), options: parse(&options) },
                    bytes,
                );
                Ok(())
            },
        )?,
    )?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "subscribe",
        Function::new(
            ctx.clone(),
            move |stream: V<'js>, filter: V<'js>| -> rquickjs::Result<f64> {
                if g.stopped() {
                    return Ok(0.0);
                }
                let (stream, filter) = (text(&stream)?, text(&filter)?);
                let mut shared = s.borrow_mut();
                let sub = shared.next_sub;
                shared.next_sub += 1;
                if shared.subscriptions.len() >= MAX_SUBSCRIPTIONS {
                    shared.flood();
                    return Ok(sub as f64);
                }
                shared.subscriptions.insert(sub);
                let bytes = stream.len() + filter.len();
                shared.push(FromHost::Subscribe { sub, stream, filter: parse(&filter) }, bytes);
                Ok(sub as f64)
            },
        )?,
    )?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "unsubscribe",
        Function::new(ctx.clone(), move |sub: f64| {
            if g.stopped() {
                return;
            }
            let mut shared = s.borrow_mut();
            let sub = sub as u64;
            if shared.subscriptions.remove(&sub) || shared.streams.remove(&sub) {
                shared.push(FromHost::Unsubscribe { sub }, 16);
            }
        })?,
    )?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "watch",
        Function::new(
            ctx.clone(),
            move |name: V<'js>,
                  params: V<'js>,
                  mount: V<'js>,
                  every: f64|
                  -> rquickjs::Result<f64> {
                if g.stopped() {
                    return Ok(0.0);
                }
                let (name, params, mount) = (text(&name)?, text(&params)?, text(&mount)?);
                let mut shared = s.borrow_mut();
                let watch = shared.next_sub;
                shared.next_sub += 1;
                if shared.subscriptions.len() + shared.watches.len() >= MAX_SUBSCRIPTIONS {
                    shared.flood();
                    return Ok(watch as f64);
                }
                shared.watches.insert(watch);
                let bytes = name.len() + params.len() + mount.len();
                let message = FromHost::Watch {
                    watch,
                    name,
                    params: parse(&params),
                    mount: (!mount.is_empty()).then_some(mount),
                    every_seconds: (every.is_finite() && every > 0.0).then_some(every),
                };
                shared.push(message, bytes);
                Ok(watch as f64)
            },
        )?,
    )?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "unwatch",
        Function::new(ctx.clone(), move |watch: f64, refresh: bool| {
            if g.stopped() {
                return;
            }
            let mut shared = s.borrow_mut();
            let watch = watch as u64;
            if !shared.watches.contains(&watch) {
                return;
            }
            if !refresh {
                shared.watches.remove(&watch);
            }
            shared.push(FromHost::Unwatch { watch, refresh }, 16);
        })?,
    )?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "scene",
        Function::new(ctx.clone(), move |mount: V<'js>, ops: V<'js>| -> rquickjs::Result<()> {
            if g.stopped() {
                return Ok(());
            }
            let (mount, ops) = (text(&mount)?, text(&ops)?);
            let bytes = mount.len() + ops.len();
            let mut ops = parse(&ops);
            // Single-pass validation of `Particles {choreography}` and `cmux.motion/1` props.
            let refused = crate::motion::sanitize_scene_batch(&mut ops);
            let mut shared = s.borrow_mut();
            for message in refused {
                shared.log("warn", &message);
            }
            shared.push(FromHost::Scene { mount, ops }, bytes);
            Ok(())
        })?,
    )?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "timer",
        Function::new(ctx.clone(), move |ms: f64, repeat: bool| -> f64 {
            if g.stopped() {
                return 0.0;
            }
            let mut shared = s.borrow_mut();
            let id = shared.next_timer;
            shared.next_timer += 1;
            if shared.timers.len() >= MAX_TIMERS {
                shared.flood();
                return id as f64;
            }
            let every =
                Duration::from_millis(if ms.is_finite() && ms > 0.0 { ms as u64 } else { 0 });
            let floor = if repeat || shared.in_timer { SLOW_TIMER } else { MIN_TIMER };
            let every = every.max(floor);
            shared
                .timers
                .insert(id, Timer { due: Instant::now() + every, repeat: repeat.then_some(every) });
            id as f64
        })?,
    )?;
    let s = shared.clone();
    native.set(
        "clearTimer",
        Function::new(ctx.clone(), move |id: f64| {
            s.borrow_mut().timers.remove(&(id as u64));
        })?,
    )?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "log",
        Function::new(
            ctx.clone(),
            move |level: V<'js>, message: V<'js>| -> rquickjs::Result<()> {
                if g.stopped() {
                    return Ok(());
                }
                let (level, message) = (text(&level)?, text(&message)?);
                let level = match level.as_str() {
                    "debug" | "info" | "warn" | "error" => level.as_str(),
                    _ => "info",
                };
                s.borrow_mut().log(level, &message);
                Ok(())
            },
        )?,
    )?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "keepState",
        Function::new(ctx.clone(), move |json: V<'js>| -> rquickjs::Result<()> {
            if g.stopped() {
                return Ok(());
            }
            let json = text(&json)?;
            let bytes = json.len();
            let values = parse(&json);
            let mut shared = s.borrow_mut();
            // Over a cap: a log line, and the supervisor keeps the last state it got.
            match crate::protocol::kept_state_refusal(&values, bytes) {
                Some(why) => shared.log("warn", &why),
                None => shared.push(FromHost::State { values }, bytes),
            }
            Ok(())
        })?,
    )?;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "commandDone",
        Function::new(
            ctx.clone(),
            move |cb: f64, ok: bool, json: V<'js>| -> rquickjs::Result<()> {
                if g.stopped() {
                    return Ok(());
                }
                let json = text(&json)?;
                let bytes = json.len();
                s.borrow_mut()
                    .push(FromHost::Done { cb: cb as u64, ok, body: parse(&json) }, bytes);
                Ok(())
            },
        )?,
    )?;
    // Pure and local: no message to the supervisor, no state.
    let g = gate.clone();
    native.set(
        "zone",
        Function::new(ctx.clone(), move |name: V<'js>, at: f64| -> rquickjs::Result<String> {
            if g.stopped() {
                return Ok(r#"{"error":"stopped"}"#.to_owned());
            }
            Ok(zone_json(&text(&name)?, at))
        })?,
    )?;
    streams::install(ctx, &native, shared, gate)?;
    ctx.globals().set("__cmuxAppNative", native)?;
    Ok(())
}

#[inline]
fn is_plain_json_str(s: &str) -> bool {
    s.bytes().all(|b| (0x20..=0x7e).contains(&b) && b != b'"' && b != b'\\')
}

pub(crate) fn gesture_context_json(gesture: Option<&str>) -> String {
    let Some(gesture) = gesture else {
        return r#"{"gesture":null}"#.to_owned();
    };
    if is_plain_json_str(gesture) {
        let mut out = String::with_capacity(14usize.saturating_add(gesture.len()));
        out.push_str(r#"{"gesture":""#);
        out.push_str(gesture);
        out.push_str(r#""}"#);
        return out;
    }
    let mut buf = Vec::with_capacity(16usize.saturating_add(gesture.len()));
    buf.extend_from_slice(br#"{"gesture":"#);
    let _ = serde_json::to_writer(&mut buf, gesture);
    buf.push(b'}');
    String::from_utf8(buf).unwrap_or_else(|_| r#"{"gesture":null}"#.to_owned())
}

/// `__cmuxAppNative.zone(name, atMs)`: an IANA zone's UTC offset and abbreviation at
/// an instant, as JSON (`{"offsetMinutes","abbreviation"}`, or `{"error"}` for a name
/// the database does not know). QuickJS has no Intl, so this is how an extension shows
/// the time in another zone (`cmux.time.zone`).
pub(crate) fn zone_json(name: &str, at_ms: f64) -> String {
    use chrono::{Offset as _, TimeZone as _};
    use chrono_tz::OffsetName as _;
    use std::fmt::Write as _;
    let Ok(tz) = name.parse::<chrono_tz::Tz>() else {
        return json!({ "error": format!("{name} is not an IANA time zone") }).to_string();
    };
    let ms = if at_ms.is_finite() { at_ms as i64 } else { 0 };
    let Some(instant) = chrono::DateTime::from_timestamp_millis(ms) else {
        return json!({ "error": format!("{at_ms} is not a time") }).to_string();
    };
    let offset = tz.offset_from_utc_datetime(&instant.naive_utc());
    let minutes = offset.fix().local_minus_utc() / 60;
    let abbreviation = offset.abbreviation().unwrap_or_default();
    if is_plain_json_str(abbreviation) {
        let mut out = String::with_capacity(42usize.saturating_add(abbreviation.len()));
        out.push_str(r#"{"abbreviation":""#);
        out.push_str(abbreviation);
        out.push_str(r#"","offsetMinutes":"#);
        let _ = write!(out, "{minutes}}}");
        return out;
    }
    json!({ "offsetMinutes": minutes, "abbreviation": abbreviation }).to_string()
}

#[cfg(test)]
mod vm_helper_tests {
    use super::*;

    #[test]
    fn zone_json_matches_serde_dom_for_valid_and_invalid_inputs() {
        use chrono::{Offset as _, TimeZone as _};
        use chrono_tz::OffsetName as _;
        for (name, at_ms) in [
            ("UTC", 0.0),
            ("Asia/Tokyo", 0.0),
            ("America/New_York", 1_780_315_200_000.0),
            ("America/New_York", 1_768_478_400_000.0),
            ("Asia/Kolkata", 1_700_000_000_000.0),
            ("Pacific/Kiritimati", 1_700_000_000_000.0),
        ] {
            let tz = name.parse::<chrono_tz::Tz>().unwrap();
            let instant = chrono::DateTime::from_timestamp_millis(at_ms as i64).unwrap();
            let offset = tz.offset_from_utc_datetime(&instant.naive_utc());
            let expected = json!({
                "offsetMinutes": offset.fix().local_minus_utc() / 60,
                "abbreviation": offset.abbreviation().unwrap_or_default(),
            })
            .to_string();
            assert_eq!(zone_json(name, at_ms), expected, "mismatch for {name}");
        }
        let err_zone: Value = serde_json::from_str(&zone_json("Mars/Olympus", 0.0)).unwrap();
        assert!(err_zone["error"].as_str().unwrap().contains("Mars/Olympus"));
        let err_time: Value = serde_json::from_str(&zone_json("UTC", 1e300)).unwrap();
        assert!(err_time["error"].as_str().unwrap().contains("is not a time"));
    }

    #[test]
    fn gesture_context_json_matches_serde_dom() {
        for gesture in [
            None,
            Some(""),
            Some("g_0123456789abcdef"),
            Some("has \"quotes\" and \\ backslash"),
            Some("line\nbreak\u{0000}and 日本語"),
        ] {
            let expected = json!({ "gesture": gesture }).to_string();
            assert_eq!(gesture_context_json(gesture), expected, "mismatch for {gesture:?}");
        }
    }
}
