//! A Pi ACP session cannot deny tools. For a stock, unambiguous
//! Pi profile a nightly review needs only one text completion. Its
//! caller supplies the review model, independently of the summarizer.

use super::*;
use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};

/// The destination of one memory piece, including schema retries and
/// citation verification. Never logged or persisted across reviews.
#[derive(Default)]
pub struct ReviewAccount(std::sync::OnceLock<Provider>);

type Review = Result<(String, Option<f64>), String>;

impl AcpmuxCompactor {
    pub(in crate::compactor) fn pi_memory_review(
        &self,
        ask: &JudgeAsk,
        purpose: JudgePurpose,
        current: Option<&dyn Fn() -> bool>,
        account: &ReviewAccount,
    ) -> Option<Review> {
        let name = ask.model.as_deref()?;
        let direct = name.strip_prefix("direct:");
        if !matches!(purpose, JudgePurpose::MemoryReview)
            || self.spec.harness != "pi"
            || self.spec.family != Family::Other
            || ask.harness.as_deref().is_some_and(|h| h != "pi")
            || ask.effort.is_some()
            || !direct.unwrap_or(name).starts_with("morph-ultra/")
        {
            return direct.map(|_| {
                Err("A direct memory review requires a Pi Morph Ultra model.".to_owned())
            });
        }
        // A pinned harness may be using a different model for summaries.
        // Construct only the text client and share its quota, never its
        // credentials, cached sessions, or agent fallback.
        // A temporary compactor would own the shared warm sessions
        // and drain them when dropped. A text client owns no sessions.
        let other;
        let http = if let Some(http) = self.morph.as_ref().filter(|route| route.model == name) {
            http
        } else {
            other = Morph::for_model(self, name, Box::new(Provider::load));
            let Some(http) = other.as_ref() else {
                return Some(Err(
                    "The selected Pi memory review model is unavailable.".to_owned()
                ));
            };
            http
        };
        Some(http.review(self, &ask.prompt, current, account))
    }
}

impl Morph {
    fn review(
        &self,
        owner: &AcpmuxCompactor,
        prompt: &str,
        selection: Option<&dyn Fn() -> bool>,
        account: &ReviewAccount,
    ) -> Review {
        let generation = self.generation.load(Ordering::Acquire);
        let static_route = || self.generation.load(Ordering::Acquire) == generation;
        let current = selection.unwrap_or(&static_route);
        // A transient quota boundary should cost this one read-only
        // request, not an hour or a replay of earlier review pieces.
        // The first permit has been dropped and its own trace recorded.
        let attempt = || {
            self.review_attempt(
                owner,
                prompt,
                selection.is_some(),
                &static_route,
                current,
                account,
            )
        };
        let failure = match attempt() {
            Ok(output) => return Ok(output),
            Err(error) => error,
        };
        let Some(delay) = failure
            .retry_after
            .filter(|d| *d <= Duration::from_secs(60))
        else {
            return Err(failure.message);
        };
        let until = Instant::now() + delay.max(Duration::from_secs(1));
        loop {
            if !current() {
                return Err("Memory review route changed while waiting to retry".into());
            }
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            std::thread::sleep(left.min(Duration::from_secs(1)));
        }
        attempt().map_err(|e| e.message)
    }

    fn review_attempt(
        &self,
        owner: &AcpmuxCompactor,
        prompt: &str,
        following: bool,
        static_route: &dyn Fn() -> bool,
        current: &dyn Fn() -> bool,
        account: &ReviewAccount,
    ) -> Result<(String, Option<f64>), ModelError> {
        let start = Instant::now();
        // A nightly backfill queues with imported history. Live
        // summaries share the quota and remain eligible to go first.
        // A following review is independent of summary invalidations.
        // Don't read engine.json while holding a shared budget lock.
        let ticket = self
            .budget
            .acquire(prompt.len(), true, || following || static_route());
        let wait = start.elapsed();
        let mut charge = None;
        let mut served = None;
        let mut sent = false;
        let changed = || ModelError::new("Memory review route changed before sending");
        let result = (|| {
            let mut permit = match ticket {
                Ok(t) => t,
                Err(AdmissionError::Changed) => return Err(changed()),
                Err(AdmissionError::Throttled(delay)) => return Err(throttled(429, delay)),
            };
            if !current() {
                return Err(changed());
            }
            let provider = (self.resolve)(owner, &self.model, Purpose::PiReview)?
                .ok_or_else(|| {
                    ModelError::setup(concat!(
                        "Cannot verify Pi's memory review account. Check the Pi profile and ",
                        "extensions, or set OPTCHAT_MEMORY_REVIEW_MODEL=direct:morph-ultra/MODEL ",
                        "to select a static Pi provider.",
                    ))
                })?;
            // Re-read Pi's settings on retry, even for a pinned model.
            // A changed endpoint, key or routing header names a different
            // destination. Never repeat the first account's review there.
            if !current() {
                return Err(changed());
            }
            let repeated = account.0.set(provider).err();
            let provider = account.0.get().ok_or_else(changed)?;
            if repeated.as_ref().is_some_and(|next| next != provider) {
                return Err(changed());
            }
            let body = json!({
                "model": self.model.trim_start_matches("direct:").trim_start_matches("morph-ultra/"),
                "messages": [{"role": "user", "content": prompt}]
            });
            sent = true;
            self.send(provider, body, &mut permit, &mut charge, &mut served)
        })()
        .map_err(|mut e| {
            e.message=e.message.replace("OpenCode compactor", "Pi memory review")
                .replace("Pi compactor", "Pi memory review");
            e
        });
        let ms = start.elapsed().as_millis() as u64;
        let wait = wait.as_millis() as u64;
        // Separate from both the summary sequence and the agent prompt ID.
        // Multiple review routes can be built in the same millisecond.
        static REVIEWS: AtomicU64 = AtomicU64::new(0);
        let seq = REVIEWS.fetch_add(1, Ordering::Relaxed);
        owner.trace.emit(
            "node",
            json!({
                "node": "memory_review",
                "usage_key": format!("review:{}:http-{seq}", owner.stamp),
                "harness": "pi",
                "transport": "chat.completions",
                "model": self.model,
                "served_model": served,
                "prompts": u32::from(sent),
                "ms": ms,
                "timing": {
                    "slot_wait_ms": wait,
                    "session_start_ms": 0,
                    "prompt_ms": ms.saturating_sub(wait)
                },
                "usage": charge.as_ref().map(|c| crate::trace::usage(&c.total)),
                "reasoning_tokens": charge.as_ref().and_then(|c| c.reasoning),
                "cost_usd": null,
                "ok": result.is_ok(),
                "error": result.as_ref().err().map(|m| owner.trace.text(&m.message))
            }),
        );
        result.map(|reply| (reply.text, None))
    }
}
