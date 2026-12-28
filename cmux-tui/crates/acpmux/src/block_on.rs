//! Type-erased `tokio::runtime::Runtime::block_on` / `Handle::block_on` bridge.
//!
//! Every direct `runtime.block_on(fut)` call monomorphizes Tokio's `Runtime::block_on`,
//! `CachedParkThread::block_on`, `enter_runtime`, and `current_thread::Context::enter`
//! state machines (~3.5–4.5 KiB of `__text` plus unwind tables per call site). Routing
//! cold CLI and daemon entry points through a single `#[inline(never)]` type-erased
//! `Pin<&mut dyn Future<Output = ()>>` bridge collapses all call sites onto one
//! instantiation per receiver type with zero heap allocation and identical semantics
//! (supporting arbitrary non-`'static`, non-`Send` futures and panic propagation).

use std::future::Future;
use std::pin::Pin;

#[inline(never)]
fn runtime_block_on_unit(
    rt: &tokio::runtime::Runtime,
    fut: Pin<&mut (dyn Future<Output = ()> + '_)>,
) {
    rt.block_on(fut);
}

#[cfg_attr(not(unix), allow(dead_code))]
#[inline(never)]
fn handle_block_on_unit(
    handle: &tokio::runtime::Handle,
    fut: Pin<&mut (dyn Future<Output = ()> + '_)>,
) {
    handle.block_on(fut);
}

/// Extension trait for driving a future to completion via a single monomorphized
/// `block_on` instantiation.
pub(crate) trait BlockOnErased {
    fn block_on_erased<F: Future>(&self, future: F) -> F::Output;
}

impl BlockOnErased for tokio::runtime::Runtime {
    fn block_on_erased<F: Future>(&self, future: F) -> F::Output {
        run(self, future)
    }
}

impl BlockOnErased for tokio::runtime::Handle {
    fn block_on_erased<F: Future>(&self, future: F) -> F::Output {
        on_handle(self, future)
    }
}

/// Runs `future` to completion on `rt` through the single monomorphized `Runtime::block_on`.
pub(crate) fn run<F: Future>(rt: &tokio::runtime::Runtime, future: F) -> F::Output {
    let mut output = None;
    let mut pending = Some(future);
    // `tokio::runtime::Runtime::block_on` only returns after `fut` resolves to `Poll::Ready(())`
    // (or unwinds on panic), so `*slot` is always populated on the first iteration.
    loop {
        if let Some(value) = output.take() {
            return value;
        }
        if let Some(inner) = pending.take() {
            let slot = &mut output;
            let fut = std::pin::pin!(async move {
                *slot = Some(inner.await);
            });
            runtime_block_on_unit(rt, fut);
        }
    }
}

/// Runs `future` to completion on `handle` through the single monomorphized `Handle::block_on`.
#[cfg_attr(not(unix), allow(dead_code))]
pub(crate) fn on_handle<F: Future>(handle: &tokio::runtime::Handle, future: F) -> F::Output {
    let mut output = None;
    let mut pending = Some(future);
    // `tokio::runtime::Handle::block_on` only returns after `fut` resolves to `Poll::Ready(())`
    // (or unwinds on panic), so `*slot` is always populated on the first iteration.
    loop {
        if let Some(value) = output.take() {
            return value;
        }
        if let Some(inner) = pending.take() {
            let slot = &mut output;
            let fut = std::pin::pin!(async move {
                *slot = Some(inner.await);
            });
            handle_block_on_unit(handle, fut);
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "block_on_tests.rs"]
mod tests;
