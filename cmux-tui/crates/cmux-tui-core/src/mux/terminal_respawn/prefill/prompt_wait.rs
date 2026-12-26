//! Waiting for the prompt a resume is typed on.

use super::*;

/// The longest wait for a running shell's prompt, and for a prompt to settle.
pub(super) const PROMPT_WAIT: Duration = Duration::from_secs(10);
/// The longest wait for a new shell's first marked prompt. A shell's startup
/// files can run silently for many seconds after login(1)'s "Last login"
/// line, longer when many terminals start at once (a classic import or a
/// respawn): 14 s for 8 oh-my-zsh shells on a busy Mac, and an upgrade can
/// bring over a hundred. Waiting is safe: a new shell runs nothing of the
/// person's before its first prompt.
const NEW_SHELL_WAIT: Duration = Duration::from_secs(5 * 60);
/// Output quiet this long counts as a settled prompt; for a running shell,
/// quiet after its first output also counts as its prompt.
pub(super) const QUIET: Duration = Duration::from_millis(400);

/// Which shell [`super::Prefill::type_on_prompt`] waits for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::mux) enum PromptWait {
    /// A shell this daemon just started: its first marked prompt (OSC 133),
    /// however long its startup files run. It cannot run a command before
    /// that prompt, so the text never lands after one the person ran.
    NewShell,
    /// A new shell an earlier daemon started and did not type in: waited for
    /// as [`Self::NewShell`], but this daemon does not know what was typed
    /// there before, so the prompt's cells are always asked.
    AdoptedNewShell,
    /// A shell that was already running (adopted): the prompt it is at now,
    /// or the next quiet one. Waiting longer could type after a command the
    /// person ran meanwhile.
    Running,
}

/// [`PromptWait::NewShell`]: until the new shell marks its prompt (OSC 133),
/// not until a quiet pause. A pause after its first output ("Last login")
/// while startup files still ran silently ended the wait before the prompt
/// came, and an imported agent was never resumed. A phase a replay restored
/// is not the new shell's: it waits too. A shell that marks no prompt is at
/// one once its line editor reads the terminal; nothing announces that, so it
/// is looked at again after each quiet interval. The stream revision last seen.
pub(super) fn wait_for_first_prompt(surface: &Surface, mut seen: u64) -> Result<u64, &'static str> {
    let deadline = Instant::now() + NEW_SHELL_WAIT;
    while !surface.try_with_terminal(|term| live_prompt(term)).unwrap_or(false)
        && !unmarked_prompt(surface)
    {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        match surface.wait_for_terminal_stream_change(seen, Some((now + QUIET).min(deadline))) {
            Ok(Some(revision)) => seen = revision,
            Ok(None) => {}
            Err(_) => return Err("terminal_ended"),
        }
    }
    Ok(seen)
}

/// [`PromptWait::Running`]: the prompt the shell is at, else output quiet
/// after its first byte. The stream revision last seen.
pub(super) fn wait_for_quiet_prompt(surface: &Surface, mut seen: u64) -> Result<u64, &'static str> {
    let deadline = Instant::now() + PROMPT_WAIT;
    let mut output = surface.try_with_terminal(|term| term.cursor_is_at_prompt()).unwrap_or(false);
    loop {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        if output && surface.try_with_terminal(|term| term.cursor_is_at_prompt()).unwrap_or(false) {
            break;
        }
        let until = if output { (now + QUIET).min(deadline) } else { deadline };
        match surface.wait_for_terminal_stream_change(seen, Some(until)) {
            Ok(Some(revision)) => {
                seen = revision;
                output = true;
            }
            Ok(None) if output => break,
            Ok(None) => {}
            Err(_) => return Err("terminal_ended"),
        }
    }
    Ok(seen)
}
