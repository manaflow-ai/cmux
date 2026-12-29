//! Part of `Hub`; see `hub/mod.rs`. A chat's permission policy held whatever mode its harness
//! runs in, on acpmux's own Claude Code backend (`claude_stdio`, and so every Claude Code
//! launcher profile, such as `claude-sr2`).
//!
//! acpmux's policy answers the questions a harness asks (`permissions.rs`), and the policy's mode
//! (`policy_mode.rs`) makes the harness ask. For Claude Code that is not enough: in `auto` (its
//! classifier decides) and for a call its own settings allow, it runs the tool without asking.
//! W5-L, 2026-11-08: chats on the `claude-sr2` profile under deny-all and under review ran a
//! `touch` and a Write with no prompt and no deny, and the daemon only warned.
//!
//! So Claude Code's PreToolUse gate (`claude_stdio/policy_gate.rs`), a hook callback that Claude
//! Code fires before every tool call in every mode, asks the hub about each call
//! ([`crate::claude_stdio::TOOL_GATE`]). The hub answers by the chat's policy as it is when the
//! call comes ([`gate_policy`], [`gate_decision`]); the agent keeps no copy of it, so a policy
//! change, a daemon restart or an agent start cannot leave the gate open:
//!
//! | policy | read, search, think | fetch | edit | read-only shell | anything else |
//! | --- | --- | --- | --- | --- | --- |
//! | deny-all | none | deny | deny | deny | deny |
//! | review | none | none | deny | allow | deny |
//! | approve-reads | none | none | ask | allow | ask |
//! | approve-edits | none | none | none | ask | ask |
//! | ask | none | none | ask | ask | ask |
//!
//! `none` lets Claude Code go on as it would (a question it then asks reaches the policy as
//! before), `allow` runs the call with no prompt, `ask` makes Claude Code ask (the policy or the
//! person then answers), and `deny` blocks the call with the reason. A chat rule (`rules.rs`)
//! decides first, as it does for an ask, and deny-all still refuses what a rule approves. In a
//! Web turn an `allow` becomes `ask`: only a person approves there (`remote_floor.rs`). Each
//! `allow` and `deny` is logged as `permission_auto`, as the policy's answers to asks are.
//!
//! The policy the gate holds is the one the chat's mode follows (`policy_mode.rs`
//! `narrow_policy`: its own, else a deny-all or review default, a lockdown). A default of ask,
//! approve-reads or approve-edits is not narrowing (chats start in full access by design).
//!
//! Deny-all denies every shell command, a read-only one too (lead, 2026-11-08: the name promises
//! it). Review is the read-only preset: its read-only shell commands run (`shell_readonly.rs`
//! decides what only reads).
//!
//! A chat whose harness has neither this gate nor another way to keep its policy does not run
//! under it (`policy_mode.rs` `require_enforced`).
//!
//! Starting a machine follows the chat's Mode too. Leo, 2026-12-01: "how do we make sure the
//! auto/ask all/etc is also scoped onto those commands?" With no narrowing policy the gate
//! answers `none`, and a Claude Code allow rule (`mcp__acpmux__*`, `Bash(cmux:*)`) would then
//! start or resume a Cloud machine in a chat whose Mode asks. So a call that starts or resumes
//! a machine ([`starts_machine`]) is `ask` whenever the chat's Mode asks; auto, full access and
//! bypass go on as before.

use super::*;
use cmux_cloud_start_core::hybrid_tools;
use cmux_json::JsonSet as _;

/// What the PreToolUse gate tells Claude Code to do with one tool call (module docs).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum GateDecision {
    /// Go on as Claude Code would: run it, or ask as its mode says.
    None,
    /// Run it with no prompt.
    Allow,
    /// Ask before it runs, whatever Claude Code's mode or settings say.
    Ask,
    /// Block it.
    Deny,
}

impl GateDecision {
    /// The value Claude Code's backend reads (`claude_stdio/policy_gate.rs`).
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Allow => "allow",
            Self::Ask => "ask",
            Self::Deny => "deny",
        }
    }
}

/// The gate's answer for one tool call of ACP kind `kind` under `policy` (module docs). `rule`:
/// the chat's rule for it; `needs_person`: it is a question only a person answers;
/// `shell_reads`: it is a shell command that only reads (`shell_readonly.rs`).
pub(crate) fn gate_decision(
    policy: PermissionPolicy,
    rule: Option<super::rules::RuleDecision>,
    kind: &str,
    needs_person: bool,
    shell_reads: bool,
) -> GateDecision {
    use super::rules::RuleDecision;
    if policy == PermissionPolicy::ApproveAll {
        return GateDecision::None;
    }
    if rule == Some(RuleDecision::Deny) {
        return GateDecision::Deny;
    }
    // deny-all refuses whatever a rule approves, as it does for an ask (`permissions.rs`).
    if policy != PermissionPolicy::DenyAll {
        match rule {
            Some(RuleDecision::Approve) => return GateDecision::Allow,
            Some(RuleDecision::Ask) => return GateDecision::Ask,
            _ => {}
        }
    }
    if needs_person {
        return GateDecision::None;
    }
    let reads = matches!(kind, "read" | "search" | "think" | "switch")
        || (kind == "fetch" && policy != PermissionPolicy::DenyAll);
    if reads || (policy == PermissionPolicy::ApproveEdits && kind == "edit") {
        return GateDecision::None;
    }
    // Approve-edits and ask never run a shell command unasked: under approve-edits its program
    // could be one the agent wrote (`permissions.rs`). Deny-all runs none.
    let reads_shell = matches!(policy, PermissionPolicy::Review | PermissionPolicy::ApproveReads);
    if kind == "execute" && shell_reads && reads_shell {
        return GateDecision::Allow;
    }
    match policy {
        PermissionPolicy::DenyAll | PermissionPolicy::Review => GateDecision::Deny,
        _ => GateDecision::Ask,
    }
}

/// Why the gate denied a call, as Claude Code shows it to the model.
fn deny_reason(policy: PermissionPolicy, by_rule: bool) -> String {
    if by_rule {
        return "acpmux denied this tool call: a permission rule of this chat refuses it"
            .to_owned();
    }
    let what = match policy {
        PermissionPolicy::Review => {
            "review allows reads, searches and read-only shell commands only"
        }
        PermissionPolicy::DenyAll => {
            "deny-all allows the file read and search tools only (Read, Grep, Glob) and denies every shell command, a read-only one too"
        }
        _ => "the policy refuses it",
    };
    format!(
        "acpmux denied this tool call: this chat's permission policy is {policy} ({what}). Do not retry it; say what you would have done instead."
    )
}

/// Whether `meta`'s agent has the PreToolUse gate: acpmux's own Claude Code backend, started by
/// a build that registers it (`claude_stdio::has_tool_gate`).
pub(super) fn has_gate(meta: &SessionMeta) -> bool {
    crate::claude_stdio::has_tool_gate(meta.agent_info.as_deref())
}

/// Whether a tool call starts or resumes a Cloud machine: the `machine_start` MCP tool on any
/// server, or a shell command that runs `cmux vm new` / `cmux vm resume` (module docs).
pub(crate) fn starts_machine(request: &Value) -> bool {
    let tool = request.pointer("/toolCall/_meta/claude/tool").and_then(Value::as_str).unwrap_or("");
    if tool.starts_with("mcp__") && tool.ends_with("__machine_start") {
        return true;
    }
    if tool != "Bash" {
        return false;
    }
    let command =
        request.pointer("/toolCall/rawInput/command").and_then(Value::as_str).unwrap_or("");
    shell_starts_machine(command)
}

fn shell_starts_machine(command: &str) -> bool {
    command.split(['\n', ';', '&', '|', '(', ')', '`']).any(|part| {
        let mut words =
            part.split_whitespace().skip_while(|w| w.contains('=') && !w.starts_with('-'));
        let Some(bin) = words.next() else { return false };
        let bin = bin.rsplit('/').next().unwrap_or(bin).trim_matches(['"', '\'']);
        if bin != "cmux" {
            return false;
        }
        let rest: Vec<&str> = words.filter(|w| !w.starts_with('-')).take(2).collect();
        matches!(rest.as_slice(), ["vm", "new" | "resume"])
    })
}

/// The policy the gate holds for `meta` under default policy `default`, or `None`: nothing to
/// hold (module docs).
pub(super) fn gate_policy(
    meta: &SessionMeta,
    default: PermissionPolicy,
) -> Option<PermissionPolicy> {
    super::policy_mode::narrow_policy(meta, default)
}

impl Hub {
    /// [`crate::claude_stdio::TOOL_GATE`]: the gate's answer for one tool call of `session`'s
    /// agent (module docs). `request` has the shape of a `session/request_permission`.
    pub(super) async fn answer_tool_gate(&self, session: &Arc<Session>, request: Value) -> Value {
        // Claude Code's own SendMessage to another session, whatever the policy: it never
        // reaches an acpmux session visibly (`native_messaging.rs`).
        if let Some(reason) = self.native_message_refusal(session, &request) {
            let record = json!({
                "permissionId": uuid::Uuid::now_v7().to_string(),
                "policy": Value::Null,
                "optionId": "reject_once",
                "request": request,
                "gate": "preToolUse",
                "reason": "native_message",
            });
            self.append(session, "mux", "permission_auto", record);
            tracing::info!(session = %session.id, "the gate refused a native SendMessage");
            return json!({"decision": GateDecision::Deny.as_str(), "reason": reason});
        }
        // The remote floor (`remote_floor.rs`): no tool of a Web turn runs once the turn may not
        // go on, whatever the policy says, and the turn ends. A turn the owner's phone drove in a
        // mode that does not ask is held here the moment the phone is removed or its Full access
        // turned off (`Hub::owner_phone_full_access`), even with no policy that narrows it.
        if Self::web_turn(session)
            && let Some(reason) = self.remote_floor_breach(session)
        {
            let record = json!({
                "permissionId": uuid::Uuid::now_v7().to_string(),
                "policy": Value::Null,
                "optionId": "reject_once",
                "request": request,
                "gate": "preToolUse",
                "reason": reason,
            });
            self.append(session, "mux", "permission_auto", record);
            // Read before the cancel: the reason names the switch that lifts it.
            let text = self.floor_refusal_text(session, reason);
            self.remote_floor_cancel(session, reason);
            return json!({"decision": GateDecision::Deny.as_str(), "reason": text});
        }
        let kind = request.pointer("/toolCall/kind").and_then(Value::as_str).unwrap_or("");
        // A hybrid start's call waits here while its machine boots, then may run there
        // (`hybrid_hold.rs`); any other chat's call goes straight on.
        let on_machine = match self.hybrid_route(session, kind).await {
            hybrid_tools::Route::OnMachine { machine } => {
                super::hybrid_hold::on_machine_answer(&request, &machine)
            }
            hybrid_tools::Route::Hold | hybrid_tools::Route::Here { .. } => None,
        };
        let default = self.config.read().await.permission_policy;
        let Some(policy) = gate_policy(&session.meta(), default) else {
            // A machine start asks whenever the chat's Mode asks (module docs).
            let decision = if starts_machine(&request) && self.web_session_asks(&session.meta()) {
                GateDecision::Ask
            } else {
                GateDecision::None
            };
            return super::hybrid_hold::with_machine(
                json!({"decision": decision.as_str()}),
                on_machine,
            );
        };
        let rule = session
            .meta()
            .permission_rules
            .as_ref()
            .and_then(|r| super::rules::decide(&r.to_value(), &request));
        let needs_person = super::questions::needs_person(&request);
        let shell_reads = kind == "execute"
            && matches!(policy, PermissionPolicy::Review | PermissionPolicy::ApproveReads)
            && self.probe_shell_reads(session, &request).await;
        let mut decision = gate_decision(policy, rule, kind, needs_person, shell_reads);
        if decision == GateDecision::Allow && self.held_web_turn(session) {
            decision = GateDecision::Ask;
        }
        let by_rule = rule == Some(super::rules::RuleDecision::Deny);
        let option = match decision {
            GateDecision::Deny => Some("reject_once"),
            GateDecision::Allow => Some("allow_once"),
            GateDecision::None | GateDecision::Ask => None,
        };
        if let Some(option) = option {
            let record = json!({
                "permissionId": uuid::Uuid::now_v7().to_string(),
                "policy": policy.to_string(),
                "rule": rule.map(|r| format!("{r:?}").to_lowercase()),
                "optionId": option,
                "request": request,
                "gate": "preToolUse",
            });
            self.append(session, "mux", "permission_auto", record);
        }
        let mut answer = json!({"decision": decision.as_str()});
        if decision == GateDecision::Deny {
            answer.set("reason", json!(deny_reason(policy, by_rule)));
            tracing::info!(session = %session.id, %policy, "the policy gate denied a tool call");
            return answer;
        }
        super::hybrid_hold::with_machine(answer, on_machine)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "policy_gate_tests.rs"]
mod tests;
