//! A memory node has no tools, files or agent history. For a plain Morph
//! Ultra route, submit its two messages to the same OpenCode or Pi provider over
//! pooled HTTPS. A Pi memory review may use its own verified account
//! through the same budget. It never borrows a picked summary route.

mod budget;
mod provider;
mod review;
pub use review::ReviewAccount;
#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::io::Read;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use optchat_host::{CompactRequest, Followup, ModelError, NodeId, Reply};
use serde_json::{Value, json};

use super::{AcpmuxCompactor, Family, Usage, node_label, trace_context};
pub(super) use budget::Budgets;
use budget::{AdmissionError, Budget};
use provider::Provider;
pub(crate) use provider::opencode_turn_models;

pub(crate) type DirectModels =
    std::collections::BTreeMap<String, Vec<(&'static str, &'static str, &'static str)>>;

const MORPH_MODELS: [(&str, &str, &str); 4] = [
    ("morph-ultra/morph-kimik31", "Kimi K3.1", "K3.1"),
    (
        "morph-ultra/morph-dsv41flash",
        "DeepSeek V4.1 Flash",
        "Flash",
    ),
    (
        "morph-ultra/morph-dsv41flash-1214",
        "DeepSeek V4.1 Flash 1214",
        "DS 1214",
    ),
    (
        "morph-ultra/morph-dsv41flash-1017",
        "DeepSeek V4.1 Flash 1017",
        "DS 1017",
    ),
];

/// Read each launcher's policy once per report. Recheck it at execution
/// time. Neither the provider config nor its credentials enter the report.
pub(crate) fn configured_models(
    port: &dyn crate::acpmux::AgentPort,
    work: &std::path::Path,
    prepared: &[String],
) -> DirectModels {
    prepared
        .iter()
        .filter_map(|harness| {
            let dir = Provider::admitted(port, work, harness, true).ok()??;
            let rows = MORPH_MODELS
                .into_iter()
                .filter(|(model, ..)| Provider::from_profile(harness, &dir, model).is_some())
                .collect();
            Some((harness.clone(), rows))
        })
        .collect()
}

impl AcpmuxCompactor {
    pub(crate) fn direct_compactor_model(&self) -> Option<&str> {
        self.morph.as_ref().map(|route| route.model.as_str())
    }

    /// The model is known at startup, before acpmux necessarily connects.
    /// Only decide whether a node can use HTTP when it is ready to send.
    pub(super) fn with_text_provider(mut self) -> Self {
        // Explicit API routes have no coding agent. Neither agent-only
        // effort nor an alternate agent may override the chosen account.
        if self
            .spec
            .model
            .as_deref()
            .is_some_and(|m| m.starts_with("direct:morph-ultra/"))
        {
            self.spec.effort = None;
            self.alternate = None;
        }
        self.morph = Morph::configured(&self, Provider::load);
        self
    }
}

#[derive(Clone, Copy)]
enum Purpose {
    Summary,
    PiReview,
}

type Resolve =
    dyn Fn(&AcpmuxCompactor, &str, Purpose) -> Result<Option<Provider>, ModelError> + Send + Sync;

pub(super) struct Morph {
    model: String,
    resolve: Box<Resolve>,
    agent: ureq::Agent,
    budget: Arc<Budget>,
    generation: AtomicU64,
    nodes: Mutex<HashMap<NodeId, Stats>>,
}

struct Charge {
    total: Usage,
    // A subset of total.output when reported by the provider. Never add
    // this field to the budget, or log the reasoning text.
    reasoning: Option<u64>,
}

struct Stats {
    generation: u64,
    served_model: Option<String>,
    opened: Instant,
    wait: Duration,
    prompts: u32,
    usage: Option<Usage>,
    reasoning: Option<u64>,
    error: Option<String>,
}

impl Morph {
    fn configured(
        owner: &AcpmuxCompactor,
        load: impl Fn(&AcpmuxCompactor, &str, Purpose) -> Result<Option<Provider>, ModelError>
        + Send
        + Sync
        + 'static,
    ) -> Option<Self> {
        let spec = &owner.spec;
        if spec.family != Family::Other
            || !matches!(spec.harness.as_str(), "opencode" | "pi")
            || spec.fast
            || spec.effort.is_some()
            || owner.alternate.is_some()
        {
            return None;
        }
        Self::for_model(owner, spec.model.as_deref()?, Box::new(load))
    }

    fn for_model(owner: &AcpmuxCompactor, model: &str, resolve: Box<Resolve>) -> Option<Self> {
        let id = model
            .strip_prefix("direct:")
            .unwrap_or(model)
            .strip_prefix("morph-ultra/")?;
        let budget = owner
            .slots
            .budgets
            .for_model(id, owner.slots.lock().max_active)?;
        Some(Self {
            model: model.to_owned(),
            resolve,
            agent: ureq::AgentBuilder::new()
                .redirects(0)
                .timeout(owner.spec.timeout)
                .build(),
            budget,
            generation: AtomicU64::new(0),
            nodes: Mutex::default(),
        })
    }

    pub(super) fn route_changed(&self) {
        self.generation.fetch_add(1, Ordering::Release);
        self.budget.wake_waiters();
    }

    pub(super) fn call(
        &self,
        owner: &AcpmuxCompactor,
        request: &CompactRequest,
        followups: &[Followup],
        started: &dyn Fn(),
    ) -> Option<Result<Reply, ModelError>> {
        // A size retry belongs to the same request, even when the user
        // changed accounts while the first response was in flight. A node
        // without HTTP stats started on an agent and must stay there.
        let generation = if followups.is_empty() {
            self.generation.load(Ordering::Acquire)
        } else {
            self.nodes
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(&request.node)?
                .generation
        };
        let opened = Instant::now();
        let bytes = request.system.len()
            + request.context.len()
            + request.step.len()
            + REFERENCES.len()
            + followups.last().map_or(0, |last| last.retry.len());
        // A budget may be shared by multiple account profiles. Cancel
        // this route's unsent tickets only. Keep all actual token charges.
        let current = || self.generation.load(Ordering::Acquire) == generation;
        let changed = || {
            let error = ModelError::new("Summary route changed before sending");
            let mut nodes = self.nodes.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(stats) = nodes.get_mut(&request.node) {
                stats.error = Some(error.message.clone());
            }
            Some(Err(error))
        };
        let permit = match self.budget.acquire(bytes, request.imported, current) {
            Ok(permit) => Ok(permit),
            Err(AdmissionError::Changed) => return changed(),
            Err(AdmissionError::Throttled(delay)) => Err(delay),
        };
        let wait = opened.elapsed();
        let mut charge = None;
        let mut served_model = None;
        let mut sent = false;
        // Recheck the daemon and resolve the key and endpoint together
        // after queueing. Never keep a revoked provider alive across nodes.
        let mut profile = (self.resolve)(owner, &self.model, Purpose::Summary);
        // A single inconclusive read (e.g. a busy OpenCode account DB)
        // would park the node as a setup error. For an explicit API pick
        // verify the whole profile again before pausing. Don't carry a
        // decision or credentials across checks, or retry an HTTP attempt.
        if self.model.starts_with("direct:") {
            for delay in [50, 150] {
                if !matches!(profile, Ok(None)) || !current() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(delay));
                if !current() {
                    return changed();
                }
                profile = (self.resolve)(owner, &self.model, Purpose::Summary);
            }
        }
        if !current() {
            return changed();
        }
        let result = match profile {
            Ok(None) if self.model.starts_with("direct:") => Err(ModelError::setup(
                "OpenCode compactor cannot verify the selected Morph Ultra API profile. Check the global provider settings or choose Automatic.",
            )),
            Ok(None) if followups.is_empty() => return None,
            Ok(None) => Err(ModelError::new(
                "OpenCode compactor settings changed during retry",
            )),
            Err(error) => Err(error),
            Ok(Some(provider)) => match permit {
                Err(delay) => Err(throttled(429, delay)),
                Ok(mut permit) => {
                    let body = messages(&self.model, request, followups);
                    sent = true;
                    self.send(&provider, body, &mut permit, &mut charge, &mut served_model)
                }
            },
        };
        let result = result.map_err(|mut error| {
            if owner.spec.harness == "pi" {
                error.message = error.message.replace("OpenCode compactor", "Pi compactor");
            }
            error
        });
        if result.is_ok() {
            started();
        }
        if let Err(error) = &result
            && error.retry_after.is_some()
        {
            owner.trace_capacity(request.node, &owner.spec.harness, error, false);
        }
        let mut nodes = self.nodes.lock().unwrap_or_else(|e| e.into_inner());
        let stats = nodes.entry(request.node).or_insert(Stats {
            generation,
            served_model: None,
            opened,
            wait: Duration::ZERO,
            prompts: 0,
            usage: None,
            reasoning: Some(0),
            error: None,
        });
        stats.wait += wait;
        if served_model.is_some() {
            stats.served_model = served_model;
        }
        stats.prompts += u32::from(sent);
        stats.error = result.as_ref().err().map(|e| e.message.clone());
        // Only report a total if every attempt reported its share.
        stats.reasoning = stats
            .reasoning
            .zip(charge.as_ref().and_then(|c| c.reasoning))
            .map(|(a, b)| a.saturating_add(b));
        if let Some(Charge { total: usage, .. }) = charge {
            let sum = stats.usage.get_or_insert_default();
            sum.input = sum.input.saturating_add(usage.input);
            sum.output = sum.output.saturating_add(usage.output);
            sum.cache_read = sum.cache_read.saturating_add(usage.cache_read);
        }
        Some(result)
    }

    fn send(
        &self,
        provider: &Provider,
        body: Value,
        permit: &mut budget::Permit<'_>,
        charge: &mut Option<Charge>,
        served_model: &mut Option<String>,
    ) -> Result<Reply, ModelError> {
        // Neither error bodies nor transport errors (which can include
        // request URLs) belong in traces or the user's chat.
        let response = match provider.request(&self.agent).send_json(body) {
            Ok(r) if r.status() == 200 => r,
            Ok(r) | Err(ureq::Error::Status(_, r)) => {
                let status = r.status();
                if matches!(status, 429 | 503 | 529) {
                    let delay = retry_after(&r).unwrap_or(optchat_host::RETRY);
                    permit.throttle(delay);
                    return Err(throttled(status, delay));
                }
                let suffix = match status {
                    400 if oversized(r) => ": maximum context length",
                    408 | 500..=599 => ": network error",
                    _ => "",
                };
                return Err(ModelError::new(format!(
                    "OpenCode compactor HTTP {status}{suffix}"
                )));
            }
            Err(ureq::Error::Transport(_)) => {
                return Err(ModelError::new("OpenCode compactor network error"));
            }
        };
        // The provider accepted the request. A broken response can still
        // have used the estimated tokens even if its usage never arrives.
        permit.received(None);
        let value = response_json(response.into_reader())?;
        *served_model = super::receipt_model(value["model"].as_str());
        *charge = counts(&value["usage"]);
        permit.received(charge.as_ref().map(|c| c.total));
        reply(&value)
    }

    pub(super) fn end(&self, owner: &AcpmuxCompactor, request: &CompactRequest) {
        let node = request.node;
        let Some(stats) = self
            .nodes
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&node)
        else {
            return;
        };
        let ms = stats.opened.elapsed().as_millis() as u64;
        let wait = stats.wait.as_millis() as u64;
        let seq = owner.prompts.fetch_add(1, Ordering::Relaxed);
        owner.trace.emit("node", json!({
            "node": node_label(node),
            "usage_key": format!("{}:http-{}-{seq}", node.name(), owner.stamp),
            "harness": owner.spec.harness,
            "transport": "chat.completions",
            "model": self.model,
            "served_model": stats.served_model,
            "ms": ms,
            "prompts": stats.prompts,
            "usage": stats.usage.as_ref().map(crate::trace::usage),
            "reasoning_tokens": stats.reasoning,
            "cost_usd": null,
            "ok": stats.error.is_none(),
            "error": stats.error.as_deref().map(|e| owner.trace.text(e)),
            "context": trace_context(request),
            "timing": {"slot_wait_ms": wait, "session_start_ms": 0, "prompt_ms": ms.saturating_sub(wait)},
        }));
        owner.say(&format!(
            "compactor {} ({}, chat completions): {ms} ms, {} prompt(s), {}",
            node_label(node),
            stats.served_model.as_deref().unwrap_or(&self.model),
            stats.prompts,
            stats.error.as_deref().unwrap_or("ok"),
        ));
    }
}

fn response_json(reader: impl Read) -> Result<Value, ModelError> {
    serde_json::from_reader(reader.take(1024 * 1024)).map_err(|error| {
        if error.is_io() || error.is_eof() {
            ModelError::new("OpenCode compactor network error")
        } else {
            ModelError::new("invalid OpenCode compactor response")
        }
    })
}

fn throttled(status: u16, delay: Duration) -> ModelError {
    // The startup probe and host capacity classifier also consume the
    // display string. Keep their wait in sync without disclosing a body.
    let seconds = delay.as_secs() + u64::from(delay.subsec_nanos() != 0);
    ModelError::new(format!(
        "OpenCode compactor HTTP {status}, retry-after: {seconds}"
    ))
    .with_retry_after(delay)
}

/// Preserve the host's size fallback without copying provider text (which
/// can echo the input, URL or credentials) into an error or a trace.
fn oversized(response: ureq::Response) -> bool {
    let Ok(value) = serde_json::from_reader::<_, Value>(response.into_reader().take(16 * 1024))
    else {
        return false;
    };
    [
        "/error/message",
        "/error/code",
        "/error/type",
        "/detail",
        "/message",
        "/error",
    ]
    .iter()
    .filter_map(|key| value.pointer(key)?.as_str())
    .any(|s| {
        s == "context_length_exceeded" || optchat_host::oversized_request(&format!("HTTP 400 {s}"))
    })
}

// Keep resolvable references searchable without making every recent
// project part of the node. The probe has no references to resolve.
const REFERENCES: &str = "For an explicit reference in <input> such as \"that service\", include the exact name from <chat> in brackets when unambiguous. Do not attach a name from <chat> without a reference.";

fn messages(model: &str, request: &CompactRequest, followups: &[Followup]) -> Value {
    let mut system = request.system.clone();
    if request.node != optchat_host::PROBE_NODE {
        system.push_str("\n\n");
        system.push_str(REFERENCES);
    }
    let mut user = format!("{}\n\n{}", request.context, request.step);
    if let Some(last) = followups.last() {
        user.push_str("\n\n");
        user.push_str(&last.retry);
    }
    json!({
        "model": model.trim_start_matches("direct:").trim_start_matches("morph-ultra/"),
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": user},
        ]
    })
}

fn retry_after(response: &ureq::Response) -> Option<Duration> {
    let header = response.header("retry-after")?.trim();
    if let Ok(seconds) = header.parse::<u64>() {
        return Some(Duration::from_secs(seconds));
    }
    let until = chrono::DateTime::parse_from_rfc2822(header).ok()?;
    until
        .signed_duration_since(chrono::Utc::now())
        .to_std()
        .ok()
}

fn counts(usage: &Value) -> Option<Charge> {
    let total = usage["prompt_tokens"].as_u64()?;
    let cached = usage["prompt_tokens_details"]["cached_tokens"]
        .as_u64()
        .or_else(|| usage["prompt_cache_hit_tokens"].as_u64())
        .unwrap_or(0)
        .min(total);
    let output = usage["completion_tokens"].as_u64()?;
    Some(Charge {
        total: Usage {
            input: total - cached,
            cache_read: cached,
            output,
            cache_write: 0,
        },
        reasoning: usage["completion_tokens_details"]["reasoning_tokens"]
            .as_u64()
            .filter(|&n| n <= output),
    })
}

fn reply(value: &Value) -> Result<Reply, ModelError> {
    let choice = &value["choices"][0];
    let message = &choice["message"];
    if !message["refusal"].is_null() || choice["finish_reason"] == "content_filter" {
        return Err(ModelError::refusal(
            "OpenCode compactor refused the request",
        ));
    }
    if choice["finish_reason"] != "stop"
        || message["role"] != "assistant"
        || !message["tool_calls"].is_null()
        || !message["function_call"].is_null()
    {
        return Err(ModelError::new("incomplete OpenCode compactor response"));
    }
    let text = message["content"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| ModelError::new("empty OpenCode compactor response"))?;
    Ok(Reply::text(super::strip_preamble(text)))
}
