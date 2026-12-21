//! Admission is by uncached input and generated tokens over the last minute.
//! Reserve before sending so a burst cannot all spend the same remaining
//! tokens. Replace estimates with the provider's counts on completion.

use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use super::super::WaitQueue;
use super::Usage;

const MINUTE: Duration = Duration::from_secs(60);

#[derive(Clone, Copy, Default)]
struct Tokens {
    input: u64,
    output: u64,
}

impl Tokens {
    fn estimate(bytes: usize) -> Self {
        // Include the message envelope and allow for code and non-ASCII text.
        // This is a reservation, never a limit on the prompt or the answer.
        Self {
            input: 32 + (bytes as u64).div_ceil(2),
            output: 1024,
        }
    }
}

#[derive(Default)]
struct Window {
    queue: WaitQueue,
    active: usize,
    reserved: Tokens,
    charges: VecDeque<(Instant, Tokens)>,
    /// After throttling, let one call establish recovery before reopening.
    resume: Option<Instant>,
}

impl Window {
    fn wait(&mut self, now: Instant, limit: Tokens, width: usize, ask: Tokens) -> Duration {
        if let Some(until) = self.resume {
            if until > now {
                return until - now;
            }
            if self.active != 0 {
                return MINUTE;
            }
        }
        if self.active >= width {
            return MINUTE;
        }
        while self.charges.front().is_some_and(|(end, _)| *end <= now) {
            self.charges.pop_front();
        }
        let mut input = self.reserved.input;
        let mut output = self.reserved.output;
        for (_, charge) in &self.charges {
            input = input.saturating_add(charge.input);
            output = output.saturating_add(charge.output);
        }
        // A single large input must still be able to make progress alone.
        if (self.active == 0 && self.charges.is_empty())
            || (input.saturating_add(ask.input) <= limit.input
                && output.saturating_add(ask.output) <= limit.output)
        {
            return Duration::ZERO;
        }
        self.charges.front().map_or(MINUTE, |(end, _)| *end - now)
    }

    fn reserve(&mut self, ask: Tokens) {
        self.active += 1;
        self.reserved.input += ask.input;
        self.reserved.output += ask.output;
    }

    fn complete(
        &mut self,
        now: Instant,
        ask: Tokens,
        charge: Option<Tokens>,
        pause: Option<Duration>,
        recovered: bool,
    ) {
        self.active -= 1;
        self.reserved.input -= ask.input;
        self.reserved.output -= ask.output;
        if let Some(tokens) = charge {
            self.charges.push_back((now + MINUTE, tokens));
        }
        if let Some(delay) = pause {
            let until = now + delay.clamp(Duration::from_secs(1), Duration::from_secs(3600));
            self.resume = Some(self.resume.map_or(until, |old| old.max(until)));
        } else if recovered {
            self.resume = None;
        }
    }
}

pub(super) struct Budget {
    limit: Tokens,
    width: usize,
    window: Mutex<Window>,
    changed: Condvar,
}

#[derive(Default)]
pub(in crate::compactor) struct Budgets {
    flash: OnceLock<Arc<Budget>>,
    kimi: OnceLock<Arc<Budget>>,
}

impl Budgets {
    /// Ultra's published uncached input and output tokens per minute.
    /// https://docs.morphllm.com/ultra-plan
    pub(super) fn for_model(&self, id: &str, jobs: usize) -> Option<Arc<Budget>> {
        let (pool, input, output, width) = match id {
            "morph-dsv41flash" | "morph-dsv41flash-1214" | "morph-dsv41flash-1017" => {
                (&self.flash, 400_000, 70_000, 4)
            }
            "morph-kimik31" => (&self.kimi, 24_290, 6_162, 2),
            _ => return None,
        };
        Some(Arc::clone(pool.get_or_init(|| {
            Arc::new(Budget {
                limit: Tokens { input, output },
                width: width.min(jobs.max(1)),
                window: Mutex::default(),
                changed: Condvar::new(),
            })
        })))
    }
}

#[derive(Debug)]
pub(super) enum AdmissionError {
    Changed,
    Throttled(Duration),
}

impl Budget {
    pub(super) fn wake_waiters(&self) {
        // Pair the notification with the waiter's check under this lock.
        let _guard = self.window.lock().unwrap_or_else(|e| e.into_inner());
        self.changed.notify_all();
    }

    pub(super) fn acquire(
        &self,
        bytes: usize,
        imported: bool,
        current: impl Fn() -> bool,
    ) -> Result<Permit<'_>, AdmissionError> {
        let ask = Tokens::estimate(bytes);
        let mut st = self.window.lock().unwrap_or_else(|e| e.into_inner());
        let q = usize::from(imported);
        let ticket = st.queue.join(q);
        loop {
            if !current() {
                st.queue.queues[q].retain(|other| *other != ticket);
                self.changed.notify_all();
                return Err(AdmissionError::Changed);
            }
            let now = Instant::now();
            let turn = st.queue.turn(q, ticket);
            let wait = if turn {
                st.wait(now, self.limit, self.width, ask)
            } else {
                MINUTE
            };
            // The host can interrupt a provider cooldown when the user
            // switches models. Don't pin the cache prefix here until then.
            // Drain in ticket order so no abandoned ticket blocks recovery.
            if turn && st.resume.is_some_and(|until| until > now) {
                st.queue.took(q);
                self.changed.notify_all();
                return Err(AdmissionError::Throttled(wait));
            }
            if wait.is_zero() {
                st.queue.took(q);
                st.reserve(ask);
                self.changed.notify_all();
                return Ok(Permit {
                    budget: self,
                    ask,
                    charge: None,
                    pause: None,
                    recovery: st.resume.is_some(),
                });
            }
            st = self
                .changed
                .wait_timeout(st, wait)
                .unwrap_or_else(|e| e.into_inner())
                .0;
        }
    }
}

pub(super) struct Permit<'a> {
    budget: &'a Budget,
    ask: Tokens,
    charge: Option<Tokens>,
    pause: Option<Duration>,
    recovery: bool,
}

impl Permit<'_> {
    pub(super) fn received(&mut self, usage: Option<Usage>) {
        self.charge = Some(usage.map_or(self.ask, |u| Tokens {
            input: u.input,
            output: u.output,
        }));
    }

    pub(super) fn throttle(&mut self, delay: Duration) {
        self.pause = Some(delay);
    }
}

impl Drop for Permit<'_> {
    fn drop(&mut self) {
        let mut st = self.budget.window.lock().unwrap_or_else(|e| e.into_inner());
        st.complete(
            Instant::now(),
            self.ask,
            self.charge,
            self.pause,
            self.recovery && self.charge.is_some(),
        );
        self.budget.changed.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LIMIT: Tokens = Tokens {
        input: 5000,
        output: 3000,
    };

    #[test]
    fn reservations_settle_to_actual_uncached_usage_and_expire() {
        let budget = Budgets::default().for_model("morph-dsv41flash", 2).unwrap();
        let mut permit = budget.acquire(6000, false, || true).unwrap();
        let ask = Tokens::estimate(6000);
        let wait = |now| budget.window.lock().unwrap().wait(now, LIMIT, 2, ask);
        // Two 3k estimates cannot both spend the same 5k.
        assert!(!wait(Instant::now()).is_zero());
        permit.received(Some(Usage {
            input: 100,
            cache_read: 2900,
            output: 100,
            ..Usage::default()
        }));
        drop(permit);
        assert_eq!(wait(Instant::now()), Duration::ZERO);
        let mut next = budget.acquire(6000, true, || true).unwrap();
        next.received(Some(Usage {
            input: 10,
            output: 2100,
            ..Usage::default()
        }));
        drop(next);
        let now = Instant::now();
        // The output budget alone holds the next call.
        assert!(!wait(now).is_zero());
        assert_eq!(wait(now + MINUTE), Duration::ZERO);
        // Even a message larger than a minute's estimate can run alone.
        assert_eq!(
            budget
                .window
                .lock()
                .unwrap()
                .wait(now + MINUTE, LIMIT, 2, Tokens::estimate(200_000)),
            Duration::ZERO
        );
    }

    #[test]
    fn throttling_is_shared_and_only_one_call_reopens_the_gate() {
        let mut st = Window::default();
        let now = Instant::now();
        let delay = Duration::from_secs(7);
        let ask = Tokens {
            input: 300,
            output: 200,
        };
        st.reserve(ask);
        st.reserve(ask);
        st.complete(now, ask, None, Some(delay), false);
        st.complete(now, ask, None, Some(Duration::from_secs(3)), false);
        assert_eq!(st.wait(now, LIMIT, 4, ask), delay);
        let reset = now + delay;
        assert_eq!(st.wait(reset, LIMIT, 4, ask), Duration::ZERO);
        st.reserve(ask);
        assert!(!st.wait(reset, LIMIT, 4, ask).is_zero());
        st.complete(reset, ask, Some(ask), None, true);
        st.reserve(ask);
        assert_eq!(st.wait(reset, LIMIT, 4, ask), Duration::ZERO);
    }

    #[test]
    fn changing_route_releases_unsent_nodes_behind_the_local_token_limit() {
        use super::super::tests;
        use crate::acpmux::Family;
        use crate::compactor::{AcpmuxCompactor, Slots};
        use crate::compactor_follow::{FollowingCompactor, Route};
        use crate::paths::Paths;
        use optchat_host::{Config, Kind, NodeId, OptChat, SystemClock};
        use std::thread;

        let home = tempfile::tempdir().unwrap();
        let spec = crate::compactor::compactor_spec(
            &Paths::new(home.path()),
            home.path(),
            "pi",
            Family::Other,
            Some("direct:morph-ultra/morph-kimik31"),
        );
        let mut model = AcpmuxCompactor::new(Arc::new(tests::Catalog), spec, Slots::new(2))
            .with_text_provider();
        let morph = model.morph.as_mut().unwrap();
        morph.resolve = Box::new(|_, _, _| panic!("a queued request used the old account"));
        let budget = morph.budget.clone();
        let model = Arc::new(model);
        let mut prior = budget.acquire(1200, false, || true).unwrap();
        prior.received(Some(Usage {
            input: 24_290,
            ..Default::default()
        }));
        drop(prior);
        let first = Route {
            harness: "pi".into(),
            model: Some("direct:morph-ultra/morph-kimik31".into()),
            family: Family::Other,
            fast: false,
        };
        let next = Route {
            harness: "opencode".into(),
            model: Some("direct:morph-ultra/morph-dsv41flash".into()),
            ..first.clone()
        };
        let picked = Arc::new(Mutex::new(first.clone()));
        let read = picked.clone();
        let summary = "user: Keep release RC-77 in staging even after signing. Only ship once QA approves build 42.";
        let (flash, server) = tests::server(
            home.path(),
            "direct:morph-ultra/morph-dsv41flash",
            vec![("200 OK", tests::response(summary))],
        );
        let following = FollowingCompactor::new(
            Box::new(move || read.lock().unwrap().clone()),
            Box::new(|_| panic!("unexpected summary route")),
            Arc::new(|_| {}),
        )
        .with_built(first, model)
        .with_built(next.clone(), flash);
        let chat = OptChat::open_with(
            home.path().join("history"),
            Config::default(),
            Arc::new(following),
            Arc::new(SystemClock),
        )
        .unwrap();
        let text =
            "Until QA approves build 42, release RC-77 must stay in staging even if signed. "
                .repeat(40);
        chat.append(Kind::User, &text).unwrap();
        let started = Instant::now();
        while budget.window.lock().unwrap().queue.queues[0].is_empty() {
            assert!(started.elapsed() < Duration::from_secs(5));
            thread::sleep(Duration::from_millis(1));
        }
        *picked.lock().unwrap() = next;
        chat.compactor_changed();
        assert!(
            chat.wait_idle(None, Some(Duration::from_secs(5))),
            "summary did not recover on the new account: {:?}",
            chat.status()
        );
        assert_eq!(chat.node(NodeId::new(0, 0)).as_deref(), Some(summary));
        assert_eq!(chat.message(0).unwrap().1, text);
        let calls = server.join().unwrap();
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0]["model"], "morph-dsv41flash");
        let window = budget.window.lock().unwrap();
        assert!(window.queue.queues[0].is_empty());
        assert_eq!(window.active, 0);
        assert_eq!(
            window.charges.len(),
            1,
            "switching cannot reset the account's budget"
        );
    }

    #[test]
    fn even_a_short_retry_after_returns_to_the_interruptible_host() {
        let budget = Budgets::default().for_model("morph-dsv41flash", 1).unwrap();
        let mut permit = budget.acquire(100, false, || true).unwrap();
        let pause = Duration::from_secs(3);
        permit.throttle(pause);
        drop(permit);
        for imported in [true, false] {
            let AdmissionError::Throttled(wait) = budget
                .acquire(100, imported, || true)
                .err()
                .expect("cooldown")
            else {
                panic!("expected a provider cooldown")
            };
            assert!(!wait.is_zero() && wait <= pause);
        }
        budget.window.lock().unwrap().resume = Some(Instant::now());
        assert!(budget.acquire(100, false, || true).is_ok());
    }

    #[test]
    fn a_long_pause_releases_every_waiter_and_leaves_no_abandoned_ticket() {
        let budget = Budgets::default().for_model("morph-dsv41flash", 1).unwrap();
        let mut permit = budget.acquire(100, false, || true).unwrap();
        permit.throttle(Duration::from_secs(1800));
        drop(permit);
        for imported in [true, false, true] {
            let AdmissionError::Throttled(wait) =
                budget.acquire(100, imported, || true).err().unwrap()
            else {
                panic!("expected a provider cooldown")
            };
            assert!(wait > optchat_host::MAX_RETRY_WAIT);
        }
        budget.window.lock().unwrap().resume = Some(Instant::now());
        assert!(budget.acquire(100, false, || true).is_ok());
    }

    #[test]
    fn cap_is_model_specific_and_respects_a_smaller_host_setting() {
        let budgets = Budgets::default();
        let flash = budgets.for_model("morph-dsv41flash", 16).unwrap();
        let dated = budgets.for_model("morph-dsv41flash-1017", 16).unwrap();
        assert!(Arc::ptr_eq(&flash, &dated));
        let december = budgets.for_model("morph-dsv41flash-1214", 16).unwrap();
        assert!(Arc::ptr_eq(&flash, &december));
        assert_eq!(flash.width, 4);
        assert_eq!(budgets.for_model("morph-kimik31", 16).unwrap().width, 2);
        assert_eq!(
            Budgets::default()
                .for_model("morph-dsv41flash", 1)
                .unwrap()
                .width,
            1
        );
        assert!(budgets.for_model("another-model", 16).is_none());
    }
}
