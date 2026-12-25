//! The stand-in tests share a process. Capture only this test and the threads its runtime starts.
use std::cell::Cell;
use tracing::dispatcher::{self, DefaultGuard, Dispatch};

pub(super) fn run(
    workers: usize,
    writer: impl std::io::Write + Clone + Send + Sync + 'static,
    test: impl Future<Output = ()>,
) {
    let subscriber = tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new("acpmux::cancel=debug"))
        .with_ansi(false)
        .with_writer(move || writer.clone())
        .finish();
    let dispatch = Dispatch::new(subscriber);
    let _scope = dispatcher::set_default(&dispatch);

    // Spawned daemon tasks can move between workers. Keep a guard on each thread until it exits.
    thread_local! {
        static SCOPE: Cell<Option<DefaultGuard>> = const { Cell::new(None) };
    }
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(workers)
        .enable_all()
        .on_thread_start(move || SCOPE.set(Some(dispatcher::set_default(&dispatch))))
        .on_thread_stop(|| SCOPE.set(None))
        .build()
        .unwrap()
        .block_on(test);
}
