//! Native `__cmuxAppNative` host bindings exposed to the QuickJS VM.

use super::json_helpers::zone_json;
use super::*;
use crate::particles::f64_to_u64_sat;

pub(super) fn parse(json: &str) -> Value {
    serde_json::from_str(json).unwrap_or(Value::Null)
}

/// A string argument of a native function, read only after the [`Gate`] check: a stopping VM's
/// call returns before it pays for copying a large string.
pub(super) fn text(value: &rquickjs::Value<'_>) -> rquickjs::Result<String> {
    value.get::<String>()
}

pub(super) fn install_native<'js>(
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
                let cb = f64_to_u64_sat(cb);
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
                let bytes = name.len().saturating_add(params.len()).saturating_add(options.len());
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
                shared.next_sub = shared.next_sub.saturating_add(1);
                if shared.subscriptions.len() >= MAX_SUBSCRIPTIONS {
                    shared.flood();
                    return Ok(sub as f64);
                }
                shared.subscriptions.insert(sub);
                let bytes = stream.len().saturating_add(filter.len());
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
            let sub = f64_to_u64_sat(sub);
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
                shared.next_sub = shared.next_sub.saturating_add(1);
                if shared.subscriptions.len().saturating_add(shared.watches.len())
                    >= MAX_SUBSCRIPTIONS
                {
                    shared.flood();
                    return Ok(watch as f64);
                }
                shared.watches.insert(watch);
                let bytes = name.len().saturating_add(params.len()).saturating_add(mount.len());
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
            let watch = f64_to_u64_sat(watch);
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
            let bytes = mount.len().saturating_add(ops.len());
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
            shared.next_timer = shared.next_timer.saturating_add(1);
            if shared.timers.len() >= MAX_TIMERS {
                shared.flood();
                return id as f64;
            }
            let every = Duration::from_millis(if ms.is_finite() { f64_to_u64_sat(ms) } else { 0 });
            let floor = if repeat || shared.in_timer { SLOW_TIMER } else { MIN_TIMER };
            let every = every.max(floor);
            shared.timers.insert(
                id,
                Timer {
                    due: Instant::now().checked_add(every).unwrap_or_else(Instant::now),
                    repeat: repeat.then_some(every),
                },
            );
            id as f64
        })?,
    )?;
    let s = shared.clone();
    native.set(
        "clearTimer",
        Function::new(ctx.clone(), move |id: f64| {
            s.borrow_mut().timers.remove(&f64_to_u64_sat(id));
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
                    .push(FromHost::Done { cb: f64_to_u64_sat(cb), ok, body: parse(&json) }, bytes);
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
