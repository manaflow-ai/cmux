//! Streams an app opens (`openStream`, FEEDBACK 5: an extension reads `terminal.attach`).
//!
//! `openStream(name, params, options, cb)` sends [`FromHost::Open`] and answers the stream's
//! sub id; the open answer resolves `cb` like a call. Items and the end arrive as `event` lines for
//! that sub. After the VM handled an item it answers [`FromHost::Consumed`], the supervisor's
//! credit for one more (`STREAM_WINDOW` in flight). The end, or `unsubscribe`, forgets the sub.

use super::*;

/// Installs `openStream` on `native`.
pub(super) fn install<'js>(
    ctx: &Ctx<'js>,
    native: &Object<'js>,
    shared: &Rc<RefCell<Shared>>,
    gate: &Gate,
) -> rquickjs::Result<()> {
    use rquickjs::Value as V;
    let (s, g) = (shared.clone(), gate.clone());
    native.set(
        "openStream",
        Function::new(
            ctx.clone(),
            move |name: V<'js>,
                  params: V<'js>,
                  options: V<'js>,
                  cb: f64|
                  -> rquickjs::Result<f64> {
                if g.stopped() {
                    return Ok(0.0);
                }
                let (name, params, options) = (text(&name)?, text(&params)?, text(&options)?);
                let cb = crate::particles::f64_to_u64_sat(cb);
                let mut shared = s.borrow_mut();
                let sub = shared.next_sub;
                shared.next_sub = shared.next_sub.saturating_add(1);
                // A repeated id (app code calling the native function itself) opens nothing.
                if shared.pending_calls.contains(&cb) {
                    return Ok(sub as f64);
                }
                let live = shared
                    .subscriptions
                    .len()
                    .saturating_add(shared.watches.len())
                    .saturating_add(shared.streams.len());
                if live >= MAX_SUBSCRIPTIONS {
                    shared.flood();
                    return Ok(sub as f64);
                }
                if shared.pending_calls.len() >= shared.max_pending_calls {
                    // Refused like a call past the cap: `app.limit` after the entry.
                    shared.outbox_bytes = shared.outbox_bytes.saturating_add(REFUSED_CALL_BYTES);
                    if shared.outbox_bytes > MAX_OUTBOX_BYTES {
                        shared.flood();
                        return Ok(sub as f64);
                    }
                    shared.overflow.push(cb);
                    return Ok(sub as f64);
                }
                shared.pending_calls.insert(cb);
                shared.streams.insert(sub);
                let bytes = name.len().saturating_add(params.len()).saturating_add(options.len());
                let (params, options) = (parse(&params), parse(&options));
                shared.push(FromHost::Open { cb, sub, name, params, options }, bytes);
                Ok(sub as f64)
            },
        )?,
    )
}

/// Before an `event` for `sub`: true when it is an item of a live stream (answered with
/// `consumed` after the VM handled it). The end forgets the stream.
pub(super) fn before_event(shared: &mut Shared, sub: u64, body: &Value) -> bool {
    if !shared.streams.contains(&sub) {
        return false;
    }
    if body.get("end").is_some() {
        shared.streams.remove(&sub);
        return false;
    }
    body.get("item").is_some()
}

/// After the VM handled an item of `sub`: credit for the next one, unless the app closed the
/// stream meanwhile (its `unsubscribe` already went out).
pub(super) fn after_item(shared: &mut Shared, sub: u64) {
    if shared.streams.contains(&sub) {
        shared.push(FromHost::Consumed { sub }, 16);
    }
}
