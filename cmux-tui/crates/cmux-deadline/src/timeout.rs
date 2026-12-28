//! Type-erased `tokio::time::timeout` / `timeout_at` wrapper.
//!
//! Every direct `tokio::time::timeout(duration, fut)` call monomorphizes
//! `tokio::time::timeout::Timeout<F>::poll`, `tokio::time::sleep`, and
//! `drop_in_place<Timeout<F>>` (~1.3 KiB of `__text` + unwind tables per
//! call site because Tokio's `Sleep` timer-wheel registration, polling,
//! and deregistration inline into every `F`).
//!
//! Isolating timer creation, polling, and drop behind `#[inline(never)]`
//! monomorphic helpers keeps each `Timeout<F>` instantiation to a tiny
//! poll shim with zero heap allocation and identical `tokio::time`
//! semantics (including `tokio::time::pause()` / `advance()`, `Duration::ZERO`
//! polling the inner future first, cooperative budgeting, and returning
//! `tokio::time::error::Elapsed`).

use std::future::{Future, Pending};
use std::mem::ManuallyDrop;
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::Duration;

use tokio::time::Instant;
use tokio::time::error::Elapsed;

/// Monomorphic timer backing [`Timeout`].
///
/// Wraps `tokio::time::Timeout<Pending<()>>` (`Pending<()>` is zero-sized)
/// so Tokio itself constructs `Elapsed` without exposing private internals,
/// while `#[inline(never)]` on creation, polling, and drop keeps `Sleep`'s
/// timer-wheel state machine out of every monomorphized `Timeout<F>`.
struct ErasedTimer(ManuallyDrop<tokio::time::Timeout<Pending<()>>>);

impl ErasedTimer {
    #[inline(never)]
    fn new(duration: Duration) -> Self {
        Self(ManuallyDrop::new(tokio::time::timeout(duration, std::future::pending())))
    }

    #[inline(never)]
    fn new_at(deadline: Instant) -> Self {
        Self(ManuallyDrop::new(tokio::time::timeout_at(deadline, std::future::pending())))
    }

    #[inline(never)]
    fn poll_elapsed(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Elapsed> {
        // SAFETY: `ErasedTimer` is `!Unpin` because `ManuallyDrop<T>` is `Unpin` iff `T: Unpin`,
        // and `tokio::time::Timeout<Pending<()>>` embeds `tokio::time::Sleep: !Unpin`.
        // We never move `self.0` out of the pin, and `Drop::drop` drops it in place.
        let inner = unsafe { self.map_unchecked_mut(|this| &mut *this.0) };
        match inner.poll(cx) {
            Poll::Ready(Err(elapsed)) => Poll::Ready(elapsed),
            Poll::Ready(Ok(())) | Poll::Pending => Poll::Pending,
        }
    }
}

impl Drop for ErasedTimer {
    #[inline(never)]
    fn drop(&mut self) {
        // SAFETY: `self.0` is dropped in place once, here, without moving it,
        // preserving `Pin`'s drop guarantee for the inner `tokio::time::Sleep`.
        unsafe { ManuallyDrop::drop(&mut self.0) };
    }
}

/// Future returned by [`timeout`] and [`timeout_at`].
#[must_use = "futures do nothing unless you `.await` or poll them"]
pub struct Timeout<F> {
    value: F,
    timer: ErasedTimer,
}

impl<F> Timeout<F> {
    /// Gets a shared reference to the underlying future.
    pub fn get_ref(&self) -> &F {
        &self.value
    }

    /// Gets a mutable reference to the underlying future.
    pub fn get_mut(&mut self) -> &mut F {
        &mut self.value
    }

    /// Consumes the timeout, returning the underlying future.
    pub fn into_inner(self) -> F {
        self.value
    }
}

impl<F: Future> Future for Timeout<F> {
    type Output = Result<F::Output, Elapsed>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: Structural pin projection to `value` and `timer`:
        // - `Timeout<F>` is `!Unpin` because `ErasedTimer` is `!Unpin`,
        // - neither field is ever moved out through `&mut Self` once pinned,
        // - `Timeout<F>` has no custom `Drop` impl, and `ErasedTimer::drop` drops in place.
        let (value, timer) = unsafe {
            let this = self.get_unchecked_mut();
            (Pin::new_unchecked(&mut this.value), Pin::new_unchecked(&mut this.timer))
        };
        if let Poll::Ready(output) = value.poll(cx) {
            return Poll::Ready(Ok(output));
        }
        match timer.poll_elapsed(cx) {
            Poll::Ready(elapsed) => Poll::Ready(Err(elapsed)),
            Poll::Pending => Poll::Pending,
        }
    }
}

/// Requires a `Future` to complete before `duration` has elapsed.
pub fn timeout<F: Future>(duration: Duration, future: F) -> Timeout<F> {
    Timeout { value: future, timer: ErasedTimer::new(duration) }
}

/// Requires a `Future` to complete before `deadline` is reached.
pub fn timeout_at<F: Future>(deadline: Instant, future: F) -> Timeout<F> {
    Timeout { value: future, timer: ErasedTimer::new_at(deadline) }
}

#[cfg(test)]
#[path = "timeout_tests.rs"]
mod tests;
