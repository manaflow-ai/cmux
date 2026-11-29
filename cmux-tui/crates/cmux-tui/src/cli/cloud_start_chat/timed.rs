//! The clock around every step of a start: what each step cost, and the step a deadline stopped in.

use super::*;

/// At most this many steps in `stages_ms`; a long wait's polls past it are counted, not listed.
const STAGES_KEPT: usize = 48;

/// A `cmux` step's name: its first two words (`cloud start-session`).
fn step_words(args: &[String]) -> String {
    args.iter().take(2).map(String::as_str).collect::<Vec<_>>().join(" ")
}

/// A [`Runner`] that times each step it runs: its words (`cloud start-session`), when it began and how long it took,
/// in milliseconds since the run began.
pub(super) struct Timed<'a> {
    inner: &'a mut dyn Runner,
    began: Instant,
    stages: Vec<Value>,
    more: usize,
    /// The start marks the run took itself ([`Runner::stage`]).
    pub(super) marks: crate::cli::start_stages::Marks,
    /// The newest step, when it began and, once it did, ended: what a deadline names ([`Timed::stopped_at`]). A step
    /// bounded by the deadline ends at it, so the newest step is the one the time ran out in.
    newest: Option<(String, Instant, Option<Instant>)>,
}

impl<'a> Timed<'a> {
    pub(super) fn new(inner: &'a mut dyn Runner) -> Self {
        let began = inner.now();
        let marks = crate::cli::start_stages::Marks::new(began);
        Self { inner, began, stages: Vec::new(), more: 0, marks, newest: None }
    }

    /// `step` starts now: said on the runner's stderr and kept until it ends.
    fn begin(&mut self, step: &str) -> Instant {
        let from = self.inner.now();
        self.inner.step_begins(step, from.saturating_duration_since(self.began).as_millis());
        self.newest = Some((step.to_owned(), from, None));
        from
    }

    fn end(&mut self, to: Instant) {
        if let Some((_, _, end)) = &mut self.newest {
            *end = Some(to);
        }
    }

    /// The step a deadline stopped: the newest, `{step, at_ms, running_ms}` (to its end, or to now while it runs).
    pub(super) fn stopped_at(&mut self) -> Option<Value> {
        let (step, from, to) = self.newest.clone()?;
        let now = to.unwrap_or_else(|| self.inner.now());
        Some(json!({
            "step": step,
            "at_ms": from.saturating_duration_since(self.began).as_millis(),
            "running_ms": now.saturating_duration_since(from).as_millis(),
        }))
    }

    /// A step that is not a `cmux` child (an app call, a link wait), from `from` to now.
    fn mark(&mut self, step: &str, from: Instant, code: i32) {
        let to = self.inner.now();
        self.end(to);
        if self.stages.len() < STAGES_KEPT {
            self.stages.push(json!({
                "step": step,
                "at": from.saturating_duration_since(self.began).as_millis(),
                "ms": to.saturating_duration_since(from).as_millis(),
                "code": code,
            }));
        } else {
            self.more += 1;
        }
    }

    pub(super) fn stages(&mut self) -> Value {
        let total = self.inner.now().saturating_duration_since(self.began).as_millis();
        json!({"steps": self.stages, "more_steps": self.more, "total": total})
    }
}

impl Timed<'_> {
    /// A `cmux` step that ran from `from` to now: its words, times, code and the app's own split of it.
    fn record(&mut self, args: &[String], from: Instant, ran: &Ran) {
        let to = self.inner.now();
        self.end(to);
        if self.stages.len() < STAGES_KEPT {
            let step = step_words(args);
            let mut entry = json!({
                "step": step,
                "at": from.saturating_duration_since(self.began).as_millis(),
                "ms": to.saturating_duration_since(from).as_millis(),
                "code": ran.code,
            });
            // The app's own split of a step it times (`cloud start-session`'s `stages_ms`: the machine, its
            // connect, the login, the tab, the agent's start), so a long step names where its time went.
            if let Some(parts) = app_stages(ran) {
                entry.set("parts", parts);
            }
            // Every clock's step, sub-steps too, the machine's own start phases and the total (`stages_detail_ms`).
            if let Some(detail) = app_detail(ran) {
                entry.set("detail", detail);
            }
            self.stages.push(entry);
        } else {
            self.more += 1;
        }
    }
}

impl Runner for Timed<'_> {
    fn cmux(&mut self, args: &[String]) -> Ran {
        let from = self.begin(&step_words(args));
        let ran = self.inner.cmux(args);
        self.record(args, from, &ran);
        ran
    }

    fn cmux_by(&mut self, args: &[String], until: Instant) -> Ran {
        let from = self.begin(&step_words(args));
        let ran = self.inner.cmux_by(args, until);
        self.record(args, from, &ran);
        ran
    }

    fn cmux_by_unless(
        &mut self,
        args: &[String],
        until: Instant,
        later: &mut dyn FnMut(&mut dyn Runner) -> Option<Instant>,
    ) -> Ran {
        let from = self.begin(&step_words(args));
        let ran = self.inner.cmux_by_unless(args, until, later);
        self.record(args, from, &ran);
        ran
    }

    fn say(&mut self, line: &str) {
        self.inner.say(line);
    }

    fn stage(&mut self, name: &str) {
        let now = self.inner.now();
        self.marks.mark(name, now);
    }

    fn pause(&mut self, duration: Duration) {
        self.inner.pause(duration);
    }

    fn now(&mut self) -> Instant {
        self.inner.now()
    }

    fn fresh_name(&mut self) -> String {
        self.inner.fresh_name()
    }

    fn until(&mut self) -> Option<Instant> {
        self.inner.until()
    }

    fn observe(
        &mut self,
        socket: &str,
        surface: u64,
        after: u64,
        wait: Duration,
    ) -> Result<Value, link_wait::Failure> {
        let from = self.begin("link observe");
        let answer = self.inner.observe(socket, surface, after, wait);
        self.mark("link observe", from, i32::from(answer.is_err()));
        answer
    }

    fn send_link(
        &mut self,
        socket: &str,
        surface: u64,
        prompt_id: &str,
        text: &str,
        wait: Duration,
    ) -> Result<Value, link_wait::SendFailure> {
        let from = self.begin("link send");
        let answer = self.inner.send_link(socket, surface, prompt_id, text, wait);
        self.mark("link send", from, i32::from(answer.is_err()));
        answer
    }

    fn app(
        &mut self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Option<Result<Value, Value>> {
        let from = self.begin(method);
        let answer = self.inner.app(method, params, timeout);
        self.mark(
            method,
            from,
            match &answer {
                Some(Ok(_)) => 0,
                Some(Err(_)) => 1,
                None => 127,
            },
        );
        answer
    }

    fn estimate(&mut self, folder: &str) -> Value {
        // The runner's own: SelfRunner says it on stderr before the machine is asked for.
        self.inner.estimate(folder)
    }
}
