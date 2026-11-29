//! Computer Use on this computer runs only when the person asked for it (cmux#67017: a terminal
//! Claude Code listed windows and took a screenshot of the person's Mac to understand a pasted
//! screenshot, unasked). The tool descriptions say so; this is the gate behind them.
//!
//! An agent's call that sees or acts on this computer (every tool but
//! [`tools::ASK_FREE`]) carries [`tools::PERSON_ASKED_ARG`]: the person's words that ask for it,
//! copied from their latest message. The bridge checks them against the person's latest prompt,
//! which it reads where the agent runs ([`PersonPrompt`]):
//!
//! - an agent chat: its hub's `personPrompt` (`_acpmux/info`, the person's own prompts only,
//!   never another agent's message or a trigger's);
//! - an agent in a cmux terminal: the daemon's last prompt of that terminal's agent (its
//!   prompt-submit hook, `list-agents` with `terminal`).
//!
//! The words found there unlock that prompt: later calls need none until the person sends
//! another. Words not in it, or no prompt of the person's at all, are refused with `not_asked`,
//! which tells the agent to ask the person. Where no prompt can be read (a client cmux did not
//! start, a daemon that answers no prompt), the stated words are taken as given: the agent still
//! has to name the person's request.
//!
//! Not gated: a call naming `machine` (another of the person's machines, an explicit choice), and
//! so a call another machine relayed (its sender named `machine`; nothing checked it there), a
//! cmux Cloud machine's own agents (a disposable VM nobody sits at; `cloud_computer` tools never
//! come here), and the `cmux computer-use` CLI, which the person runs. Only this computer, where
//! the person sits, is gated. Like every agent-side check here, it
//! is no sandbox: the same process can run the CLI.

use std::sync::Mutex;
use std::time::{Duration, Instant};

use cmux_computer_use::tools;
use serde_json::{Map, Value};

/// The most of a prompt kept and compared (characters).
pub const KEPT_CHARS: usize = 16 * 1024;
/// The fewest letters or digits the person's words must have: enough that "a" or "." does not
/// pass for a request.
const MIN_WORD_CHARS: usize = 3;
/// How long a grant holds without reading the person's prompt again: a script's loop of calls
/// (`cu.wait`, a batch of reads) costs one read of the chat's detail, not one a call. A new
/// message of the person's needs its own request from the first call after this.
pub const RECHECK: Duration = Duration::from_secs(5);
/// The refusal's code.
pub const NOT_ASKED: &str = "not_asked";

/// A prompt as the hub keeps it ([`KEPT_CHARS`]).
pub fn kept(text: &str) -> String {
    text.chars().take(KEPT_CHARS).collect()
}

/// The person's latest prompt, as the agent's host knows it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PersonPrompt {
    /// The host answered: their latest prompt, or `None` when they sent none it knows of.
    Known(Option<String>),
    /// No host can say (a client cmux did not start, a host older than the check).
    Unknown,
}

/// `text` for comparing: lower case, letters and digits only, words split by one space, so
/// quoting with other punctuation, quote marks or line breaks still matches.
fn folded(text: &str) -> String {
    let mut out = String::new();
    for word in text.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()) {
        if !out.is_empty() {
            out.push(' ');
        }
        out.extend(word.chars().flat_map(char::to_lowercase));
    }
    out
}

/// Whether the person's words `quote` are in `prompt`, as whole words.
pub fn quoted_in(quote: &str, prompt: &str) -> bool {
    let quote = folded(quote);
    if quote.chars().filter(|c| c.is_alphanumeric()).count() < MIN_WORD_CHARS {
        return false;
    }
    format!(" {} ", folded(prompt)).contains(&format!(" {quote} "))
}

/// A stable mark of one prompt, so a grant holds for it and ends with the next.
fn mark(prompt: &str) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    folded(prompt).hash(&mut hasher);
    hasher.finish()
}

/// What the gate remembers for one agent session.
pub struct Gate {
    state: Mutex<State>,
    recheck: Duration,
}

#[derive(Default)]
struct State {
    /// The prompt whose words unlocked Computer Use (its [`mark`]); `Some(None)` after the
    /// words were taken as given where no prompt could be read.
    granted: Option<Option<u64>>,
    /// When a read last found the grant holding.
    checked: Option<Instant>,
}

impl Default for Gate {
    fn default() -> Self {
        Self::with_recheck(RECHECK)
    }
}

/// Why a call was refused: the `not_asked` message.
fn refusal(detail: &str) -> String {
    format!(
        "Not run: Computer Use on the person's computer (screenshots, window and app lists, \
         clicks, typing) runs only when the person asks for it in this conversation. {detail} \
         A pasted screenshot or a question about one is not a request: read the image you were \
         given. If the person did ask, call again with person_asked set to their words that ask \
         for it, copied exactly from their latest message. If they did not, do the task without \
         Computer Use, or ask them first and wait for their answer; never take this step on your \
         own. (cmux Cloud machines and their cloud_computer tools are not limited by this.)"
    )
}

impl Gate {
    /// A gate that trusts a grant for `recheck` before it reads the person's prompt again.
    pub fn with_recheck(recheck: Duration) -> Self {
        Self { state: Mutex::default(), recheck }
    }

    /// Checks one call of tool `name` on this computer, taking [`tools::PERSON_ASKED_ARG`] out
    /// of `arguments` first in every case (the worker never sees it). `prompt` reads the
    /// person's latest prompt, only when the call needs it. `Err` is the refusal's message.
    pub fn check(
        &self,
        name: &str,
        arguments: &mut Map<String, Value>,
        prompt: impl FnOnce() -> PersonPrompt,
    ) -> Result<(), String> {
        let quote = arguments
            .remove(tools::PERSON_ASKED_ARG)
            .and_then(|v| v.as_str().map(str::trim).map(str::to_owned))
            .filter(|q| !q.is_empty());
        if !tools::needs_person_ask(name) {
            return Ok(());
        }
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let fresh = state.checked.is_some_and(|at| at.elapsed() < self.recheck);
        if state.granted.is_some() && fresh {
            return Ok(());
        }
        let State { granted, checked } = &mut *state;
        let result = Self::decide(granted, quote, prompt());
        *checked = result.is_ok().then(Instant::now);
        result
    }

    /// The decision for one read of the person's latest prompt.
    fn decide(
        granted: &mut Option<Option<u64>>,
        quote: Option<String>,
        prompt: PersonPrompt,
    ) -> Result<(), String> {
        match prompt {
            PersonPrompt::Known(None) => Err(refusal(
                "The person has sent no message in this conversation that cmux knows of (another \
                 agent's message is not the person's).",
            )),
            PersonPrompt::Known(Some(latest)) => {
                let latest_mark = mark(&latest);
                if *granted == Some(Some(latest_mark)) {
                    return Ok(());
                }
                match quote {
                    Some(quote) if quoted_in(&quote, &latest) => {
                        *granted = Some(Some(latest_mark));
                        Ok(())
                    }
                    Some(quote) => Err(refusal(&format!(
                        "person_asked {:?} is not in the person's latest message.",
                        quote.chars().take(120).collect::<String>()
                    ))),
                    None if granted.is_some() => Err(refusal(
                        "The person has sent a new message since they asked: a request in it is \
                         needed again.",
                    )),
                    None => Err(refusal("The call has no person_asked.")),
                }
            }
            PersonPrompt::Unknown => match quote {
                _ if granted.is_some() => Ok(()),
                Some(quote)
                    if folded(&quote).chars().filter(|c| c.is_alphanumeric()).count()
                        >= MIN_WORD_CHARS =>
                {
                    *granted = Some(None);
                    Ok(())
                }
                _ => Err(refusal("The call has no person_asked.")),
            },
        }
    }
}

/// Whether this process runs where the gate holds: not on a cmux Cloud machine.
pub fn applies_here() -> bool {
    !crate::cloud_host::is_cloud_vm()
}

/// The terminal a bridge session key names (`terminal:<id>:<pid>`, cmux-tui
/// `agent_computer_use.rs`).
pub fn terminal_of(session: &str) -> Option<&str> {
    let rest = session.strip_prefix("terminal:")?;
    let (terminal, _pid) = rest.rsplit_once(':')?;
    (!terminal.is_empty()).then_some(terminal)
}

/// The person's latest prompt in a daemon's `list-agents` answer for one terminal: its
/// `last_prompt_text`; `Unknown` when the daemon answers no such field (older than the check).
pub fn from_agent_list(data: &Value, terminal: &str) -> PersonPrompt {
    let Some(rows) = data.get("agents").and_then(Value::as_array) else {
        return PersonPrompt::Unknown;
    };
    let row = rows.iter().find(|row| row["terminal_id"].as_str() == Some(terminal));
    match row {
        // No agent the daemon knows in the terminal (its hooks are off): it cannot say.
        None => PersonPrompt::Unknown,
        Some(row) => match row.get("last_prompt_text") {
            None => PersonPrompt::Unknown,
            Some(text) => PersonPrompt::Known(
                text.as_str().filter(|t| !t.trim().is_empty()).map(str::to_owned),
            ),
        },
    }
}

/// The person's latest prompt in a hub's `_acpmux/info` answer: `personPrompt`; `Unknown` when
/// the hub answers no such field (older than the check).
pub fn from_info(info: &Value) -> PersonPrompt {
    match info.get("personPrompt") {
        None => PersonPrompt::Unknown,
        Some(text) => {
            PersonPrompt::Known(text.as_str().filter(|t| !t.trim().is_empty()).map(str::to_owned))
        }
    }
}

#[cfg(test)]
#[path = "person_ask_tests.rs"]
mod tests;
