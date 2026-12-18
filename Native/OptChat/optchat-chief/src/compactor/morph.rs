//! A memory node has no tools, files or agent history. For a plain Morph
//! Ultra route, submit its two messages to the same OpenCode provider over
//! pooled HTTPS. Only CompactModel calls come here. Descriptions, judges,
//! reviews and turns continue to use their own harnesses.

mod budget;
mod provider;
#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::io::Read;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use optchat_host::{CompactRequest, Followup, ModelError, NodeId, Reply};
use serde_json::{Value, json};

use super::{AcpmuxCompactor, Family, Usage, node_label, trace_context};
use budget::Budget;
pub(super) use budget::Budgets;
use provider::Provider;

impl AcpmuxCompactor {
    pub(crate) fn direct_compactor_model(&self) -> Option<&str> {
        self.morph.as_ref().map(|route| route.model.as_str())
    }

    /// Resolve once per selected route, after harness admission. Unsupported
    /// configurations keep the agent path; a failed HTTP request never
    /// launches a second, more expensive request through the harness.
    pub(super) fn with_text_provider(mut self) -> Self {
        if let Some(morph) = Morph::configured(&self, Provider::load) {
            self.say(&format!(
                "compactor: {} text nodes via chat completions",
                morph.model
            ));
            self.morph = Some(morph);
        }
        self
    }
}

type Resolve = dyn Fn(&str) -> Option<Provider> + Send + Sync;

pub(super) struct Morph {
    model: String,
    resolve: Box<Resolve>,
    agent: ureq::Agent,
    budget: Arc<Budget>,
    nodes: Mutex<HashMap<NodeId, Stats>>,
}

struct Stats {
    opened: Instant,
    wait: Duration,
    prompts: u32,
    usage: Option<Usage>,
    error: Option<String>,
}

impl Morph {
    fn configured(
        owner: &AcpmuxCompactor,
        load: impl Fn(&str) -> Option<Provider> + Send + Sync + 'static,
    ) -> Option<Self> {
        let spec = &owner.spec;
        if spec.family != Family::Other
            || spec.harness != "opencode"
            || spec.fast
            || spec.effort.is_some()
            || owner.alternate.is_some()
        {
            return None;
        }
        let model = spec.model.as_deref()?;
        let id = model.strip_prefix("morph-ultra/")?;
        let budget = owner
            .slots
            .budgets
            .for_model(id, owner.slots.lock().max_active)?;
        let catalog = owner.port.harness_catalog().ok()?;
        let admitted = crate::harness_gate::admit(&catalog, &spec.harness).ok()?;
        let profile = &catalog["harnesses"][&admitted.profile];
        if !plain_opencode(profile) {
            return None;
        }
        load(model)?;
        Some(Self {
            model: model.to_owned(),
            resolve: Box::new(load),
            agent: ureq::AgentBuilder::new()
                .redirects(0)
                .timeout(spec.timeout)
                .build(),
            budget,
            nodes: Mutex::default(),
        })
    }

    pub(super) fn call(
        &self,
        owner: &AcpmuxCompactor,
        request: &CompactRequest,
        followups: &[Followup],
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        let opened = Instant::now();
        let bytes = request.system.len()
            + request.context.len()
            + request.step.len()
            + REFERENCES.len()
            + followups.last().map_or(0, |last| last.retry.len());
        let mut permit = self.budget.acquire(bytes, request.imported);
        let wait = opened.elapsed();
        let mut usage = None;
        let body = messages(&self.model, request, followups);
        let result = self.send(body, &mut permit, &mut usage);
        drop(permit);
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
            opened,
            wait: Duration::ZERO,
            prompts: 0,
            usage: None,
            error: None,
        });
        stats.wait += wait;
        stats.prompts += 1;
        stats.error = result.as_ref().err().map(|e| e.message.clone());
        if let Some(usage) = usage {
            let sum = stats.usage.get_or_insert_default();
            sum.input = sum.input.saturating_add(usage.input);
            sum.output = sum.output.saturating_add(usage.output);
            sum.cache_read = sum.cache_read.saturating_add(usage.cache_read);
        }
        result
    }

    fn send(
        &self,
        body: Value,
        permit: &mut budget::Permit<'_>,
        usage: &mut Option<Usage>,
    ) -> Result<Reply, ModelError> {
        // Neither error bodies nor transport errors (which can include
        // request URLs) belong in traces or the user's chat.
        // Re-read the endpoint and key together after waiting. A long-lived
        // host must not keep sending to a revoked provider or using an old key.
        let provider = (self.resolve)(&self.model)
            .ok_or_else(|| ModelError::setup("OpenCode compactor provider changed"))?;
        let response = match provider.request(&self.agent).send_json(body) {
            Ok(r) if r.status() == 200 => r,
            Ok(r) | Err(ureq::Error::Status(_, r)) => {
                let status = r.status();
                let mut error = ModelError::new(format!("compactor HTTP {status}"));
                if matches!(status, 429 | 503 | 529) {
                    let delay = retry_after(&r).unwrap_or(optchat_host::RETRY);
                    permit.throttle(delay);
                    error = error.with_retry_after(delay);
                }
                return Err(error);
            }
            Err(ureq::Error::Transport(_)) => {
                return Err(ModelError::new("compactor connection failed"));
            }
        };
        let value: Value = serde_json::from_reader(response.into_reader().take(1024 * 1024))
            .map_err(|_| ModelError::new("invalid compactor response"))?;
        *usage = counts(&value["usage"]);
        permit.received(*usage);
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
            "ms": ms,
            "prompts": stats.prompts,
            "usage": stats.usage.as_ref().map(crate::trace::usage),
            "cost_usd": null,
            "ok": stats.error.is_none(),
            "error": stats.error.as_deref().map(|e| owner.trace.text(e)),
            "context": trace_context(request),
            "timing": {"slot_wait_ms": wait, "session_start_ms": 0, "prompt_ms": ms.saturating_sub(wait)},
        }));
        owner.say(&format!(
            "compactor {} ({}, chat completions): {ms} ms, {} prompt(s), {}",
            node_label(node),
            self.model,
            stats.prompts,
            stats.error.as_deref().unwrap_or("ok"),
        ));
    }
}

fn plain_opencode(profile: &Value) -> bool {
    let Some([exe, subcommand]) = profile["argv"].as_array().map(Vec::as_slice) else {
        return false;
    };
    exe.as_str()
        .and_then(|p| Path::new(p).file_name())
        .is_some_and(|s| s == "opencode")
        && subcommand == "acp"
        && profile["env"].is_null()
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
        "model": model.trim_start_matches("morph-ultra/"),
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

fn counts(usage: &Value) -> Option<Usage> {
    let total = usage["prompt_tokens"].as_u64()?;
    let cached = usage["prompt_tokens_details"]["cached_tokens"]
        .as_u64()
        .or_else(|| usage["prompt_cache_hit_tokens"].as_u64())
        .unwrap_or(0)
        .min(total);
    Some(Usage {
        input: total - cached,
        cache_read: cached,
        output: usage["completion_tokens"].as_u64()?,
        cache_write: 0,
    })
}

fn reply(value: &Value) -> Result<Reply, ModelError> {
    let choice = &value["choices"][0];
    let message = &choice["message"];
    if !message["refusal"].is_null() || choice["finish_reason"] == "content_filter" {
        return Err(ModelError::refusal("compactor refused the request"));
    }
    if choice["finish_reason"] != "stop"
        || message["role"] != "assistant"
        || !message["tool_calls"].is_null()
        || !message["function_call"].is_null()
    {
        return Err(ModelError::new("incomplete compactor response"));
    }
    let text = message["content"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| ModelError::new("empty compactor response"))?;
    Ok(Reply::text(text))
}
