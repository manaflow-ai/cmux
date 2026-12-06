//! A future that a large async fn awaits, built in a frame of its own and polled from the heap.
//!
//! A request is polled through a chain of async fns: the connection's request task,
//! `server::list_reply::scope`, `server::chats::route`, `server::requests::handle_request`,
//! `server::requests::dispatch_request`, then the hub. Each poll is a stack frame, and the whole
//! chain is on the worker's stack at once. A build without optimization (acpmux is opt-level 0
//! in the dev profile, which every test and debug build uses) keeps a separate stack slot for
//! each future that a function awaits, in every match arm, not only the arm that runs, and copies
//! each future through two of them. On Linux x86_64 the poll frame of `dispatch_request` (about
//! 130 awaits) was 744 KiB, and the chain needed 2.1-2.3 MiB: more than tokio's 2 MiB worker
//! stack. An in-process hub on such a worker aborted with "has overflowed its stack" (cmux-tui
//! `agent_message_launch_credential` and `agent_message_reply_in_place`, 2026-11-02). The acpmux
//! daemon gives its workers 8 MiB (`cli::entry::WORKER_STACK_BYTES`); that is room for the
//! hub's deeper paths, not for this chain.
//!
//! `heap(|| f(..)).await` builds the future of `f` inside [`heap`], whose frame is gone before
//! the first poll, and moves it to the heap: the frame that awaits it keeps one pointer. Use it
//! on the request path for a future of a few KiB or more (`-Zprint-type-sizes` gives the size).
//! `tests/request_stack.rs` runs requests on a 2 MiB worker.

use std::any::Any;
use std::future::Future;
use std::marker::PhantomData;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Type-erased boxed future so large dispatchers hold one pointer and one `.await` state
/// instead of a concrete generator variant per arm.
pub(crate) type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Synchronous vs asynchronous result of a type-erased dispatcher: sync arms avoid heap boxing.
pub(crate) enum DispatchOutcome<'a, T> {
    Ready(T),
    Pending(BoxFuture<'a, T>),
}

/// The future that `make` returns, boxed. Never inlined, so the future is never in the frame of
/// the caller, in any build.
#[inline(never)]
pub(crate) fn heap<F: Future>(make: impl FnOnce() -> F) -> Pin<Box<F>> {
    Box::pin(make())
}

/// Like [`heap`], erasing the concrete future type so large match dispatchers do not generate
/// per-arm state-machine poll/drop glue.
#[inline(never)]
pub(crate) fn box_fut<'a, F>(make: impl FnOnce() -> F) -> BoxFuture<'a, F::Output>
where
    F: Future + Send + 'a,
{
    Box::pin(make())
}

/// Typed handle returned by [`spawn_blocking`], backed by a single type-erased
/// `tokio::task::JoinHandle<Box<dyn Any + Send>>` so every blocking call in the crate shares
/// ONE `BlockingTask` and ONE `tokio::runtime::task::harness::Harness` monomorphization.
pub(crate) struct BlockingHandle<R> {
    inner: tokio::task::JoinHandle<Box<dyn Any + Send>>,
    _marker: PhantomData<R>,
}

impl<R> Unpin for BlockingHandle<R> {}

impl<R> BlockingHandle<R> {
    #[allow(dead_code)]
    pub(crate) fn abort(&self) {
        self.inner.abort();
    }

    #[allow(dead_code)]
    pub(crate) fn is_finished(&self) -> bool {
        self.inner.is_finished()
    }

    #[allow(dead_code)]
    pub(crate) fn abort_handle(&self) -> tokio::task::AbortHandle {
        self.inner.abort_handle()
    }
}

impl<R: Send + 'static> Future for BlockingHandle<R> {
    type Output = Result<R, tokio::task::JoinError>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        Pin::new(&mut self.inner).poll(cx).map(|res| {
            res.map(|boxed| {
                *boxed
                    .downcast::<R>()
                    .expect("heap_future::BlockingHandle type mismatch")
            })
        })
    }
}

/// Type-erased `tokio::task::spawn_blocking`: collapses hundreds of distinct `BlockingTask<F>`
/// and `tokio::runtime::task::harness::Harness` monomorphizations down to ONE across the crate.
#[inline]
pub(crate) fn spawn_blocking<R: Send + 'static>(
    f: impl FnOnce() -> R + Send + 'static,
) -> BlockingHandle<R> {
    BlockingHandle {
        inner: spawn_blocking_erased(Box::new(move || Box::new(f()) as Box<dyn Any + Send>)),
        _marker: PhantomData,
    }
}

#[inline(never)]
fn spawn_blocking_erased(
    f: Box<dyn FnOnce() -> Box<dyn Any + Send> + Send + 'static>,
) -> tokio::task::JoinHandle<Box<dyn Any + Send>> {
    tokio::task::spawn_blocking(f)
}
