//! A Pi ACP session cannot deny tools. For a stock, unambiguous
//! Pi profile a nightly review needs only one text completion. Its
//! caller supplies the review model, independently of the summarizer.

use super::*;
use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};

type Review = Result<(String, Option<f64>), String>;

impl AcpmuxCompactor {
    pub(in crate::compactor) fn pi_memory_review(
        &self,
        ask: &JudgeAsk,
        purpose: JudgePurpose,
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
        let Some(http) = self.morph.as_ref().filter(|http| http.model == name) else {
            return Some(Err(
                "The selected Pi memory review model is unavailable.".to_owned()
            ));
        };
        Some(http.review(self, &ask.prompt))
    }
}

impl Morph {
    fn review(&self, owner: &AcpmuxCompactor, prompt: &str) -> Review {
        let generation = self.generation.load(Ordering::Acquire);
        let current = || self.generation.load(Ordering::Acquire) == generation;
        let start = Instant::now();
        // A nightly backfill queues with imported history. Live
        // summaries share the quota and remain eligible to go first.
        let ticket = self.budget.acquire(prompt.len(), true, current);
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
            // Check for custom Pi extensions here, after waiting for quota.
            let provider = (self.resolve)(owner, &self.model)?.ok_or_else(|| {
                ModelError::setup(
                    "Cannot verify Pi's memory review account. Check the Pi profile and extensions, \\
                     or set OPTCHAT_MEMORY_REVIEW_MODEL=direct:morph-ultra/MODEL to select a static Pi provider.",
                )
            })?;
            if !current() {
                return Err(changed());
            }
            let body = json!({
                "model": self.model.trim_start_matches("direct:").trim_start_matches("morph-ultra/"),
                "messages": [{"role": "user", "content": prompt}]
            });
            sent = true;
            self.send(provider, body, &mut permit, &mut charge, &mut served)
        })()
        .map_err(|e| {
            e.message
                .replace("OpenCode compactor", "Pi memory review")
                .replace("Pi compactor", "Pi memory review")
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
                "error": result.as_ref().err().map(|m| owner.trace.text(m))
            }),
        );
        result.map(|reply| (reply.text, None))
    }
}
