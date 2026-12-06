//! Test seams of a burst of creations (SPLIT BURST). The hooks are no-ops
//! outside tests; the waits they count run in every build.

use super::*;

/// Test seams of a burst of creations (SPLIT BURST): a hook a creation runs
/// once before its effect, and the count of creations that wait while
/// another creation holds the creation path.
#[cfg(any(test, feature = "test-support"))]
#[derive(Default)]
pub struct CreationBurstSeams {
    before_effect: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    before_fence: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    launch: Mutex<Option<LaunchHook>>,
    waiting: AtomicUsize,
}

/// The hook of [`Mux::set_creation_launch_hook_for_test`].
#[cfg(any(test, feature = "test-support"))]
type LaunchHook = Arc<dyn Fn(u64, bool) + Send + Sync>;

impl Mux {
    /// Runs `hook` once, in the next group leader, after it joined its
    /// group and before it takes the creation fence. A request for the quick
    /// terminal that lost its plan runs it too, before its wait for that
    /// fence: the one that comes first takes the hook.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_creation_before_fence_hook_for_test(&self, hook: Box<dyn FnOnce() + Send>) {
        *self.creation_burst_seams.before_fence.lock().unwrap_or_else(PoisonError::into_inner) =
            Some(hook);
    }

    /// The hook of [`Self::set_creation_before_fence_hook_for_test`];
    /// nothing outside tests.
    pub fn run_creation_before_fence_hook(&self) {
        #[cfg(any(test, feature = "test-support"))]
        {
            let hook = self
                .creation_burst_seams
                .before_fence
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .take();
            if let Some(hook) = hook {
                hook();
            }
        }
    }

    /// Runs `hook` once, in the next creation, right before its effect.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_creation_before_effect_hook_for_test(&self, hook: Box<dyn FnOnce() + Send>) {
        *self.creation_burst_seams.before_effect.lock().unwrap_or_else(PoisonError::into_inner) =
            Some(hook);
    }

    /// The hook of [`Self::set_creation_before_effect_hook_for_test`];
    /// nothing outside tests.
    pub fn run_creation_before_effect_hook(&self) {
        #[cfg(any(test, feature = "test-support"))]
        if let Some(hook) = self
            .creation_burst_seams
            .before_effect
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
        {
            hook();
        }
    }

    /// Runs `hook` in the launch job of each creation of a connection, on the
    /// terminal work pool: with `false` when the launch step is done and
    /// before the creation can commit, and with `true` when the job has
    /// committed what it could. The number is the creation's place in its
    /// connection's request order. A test holds the first call to let the
    /// launches end in an order of its choice.
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_creation_launch_hook_for_test(
        &self,
        hook: impl Fn(u64, bool) + Send + Sync + 'static,
    ) {
        *self.creation_burst_seams.launch.lock().unwrap_or_else(PoisonError::into_inner) =
            Some(Arc::new(hook));
    }

    /// The hook of [`Self::set_creation_launch_hook_for_test`]; nothing
    /// outside tests.
    pub fn run_creation_launch_hook(&self, seq: u64, ended: bool) {
        #[cfg(any(test, feature = "test-support"))]
        {
            let hook = self
                .creation_burst_seams
                .launch
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .clone();
            if let Some(hook) = hook {
                hook(seq, ended);
            }
        }
        #[cfg(not(any(test, feature = "test-support")))]
        let _ = (seq, ended);
    }

    /// Creations that wait right now while another creation holds the
    /// creation path.
    #[cfg(any(test, feature = "test-support"))]
    pub fn creations_waiting_for_test(&self) -> usize {
        self.creation_burst_seams.waiting.load(Ordering::SeqCst)
    }

    /// Runs `wait`, a creation's wait for another creation, counted for
    /// [`Self::creations_waiting_for_test`]; outside tests only `wait`.
    pub fn creation_wait<T>(&self, wait: impl FnOnce() -> T) -> T {
        #[cfg(any(test, feature = "test-support"))]
        self.creation_burst_seams.waiting.fetch_add(1, Ordering::SeqCst);
        let value = wait();
        #[cfg(any(test, feature = "test-support"))]
        self.creation_burst_seams.waiting.fetch_sub(1, Ordering::SeqCst);
        value
    }
}
