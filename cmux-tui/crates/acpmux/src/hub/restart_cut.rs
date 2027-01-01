//! What cut a turn off, for the continuation that goes on with it (`restart_resume.rs`): the
//! `reason` its records carry and how its text opens.

const STAYED: &str = "This chat did not move: a move to another machine stopped your previous \
                      turn and then did not happen. You are still on this machine, with the same \
                      files; processes you started may have ended with the turn.";

/// What cut the turn off.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::hub) enum Cut {
    /// The daemon restarted (an update or a crash).
    Restart,
    /// The chat moved to another machine (`transfer_out.rs`).
    Move,
    /// It moved at a tool boundary, with nothing of the turn left running: a [`Cut::Move`] whose
    /// continuation says so (`"silent": true` in its provenance), so a harness that can go on
    /// from its own transcript does, and the text is never written
    /// (`claude_stdio/resume_cut.rs`). Any other harness gets the text as after `Cut::Move`.
    MoveAtBoundary,
}

impl Cut {
    /// The `reason` of its records and provenance.
    pub(in crate::hub) fn reason(self) -> &'static str {
        match self {
            Cut::Restart => "daemon_restart",
            Cut::Move | Cut::MoveAtBoundary => "moved",
        }
    }

    /// Whether `reason` is a queued continuation's, which goes ahead of what waited behind the
    /// cut turn and is no waiting retry (`queue.rs`, `auto_resume/restore.rs`). `machine_takeover`
    /// is a Cloud v1 takeover's, which only a queue saved before its removal still holds.
    pub(in crate::hub) fn queued(reason: Option<&str>) -> bool {
        matches!(reason, Some("daemon_restart" | "moved" | "machine_takeover"))
    }

    /// A [`Cut::Move`] continuation's text for a move that did not happen (`transfer_out.rs`
    /// `queue_carried`): the same turn, told it is still on this machine. `None` for any other
    /// text.
    ///
    /// `why` is what ended the move, in the mover's words (`transfer_out.rs` `abort_why`): the
    /// agent and the person read it in the chat instead of a move that silently did not happen.
    pub(in crate::hub) fn unmoved(text: &str, why: Option<&str>) -> Option<String> {
        let why = why
            .map(|why| format!(" The move ended because: {}.", why.trim_end_matches('.')))
            .unwrap_or_default();
        text.strip_prefix(Cut::Move.opening()).map(|rest| format!("{STAYED}{why}{rest}"))
    }

    pub(super) fn opening(self) -> &'static str {
        match self {
            Cut::Restart => {
                "acpmux restarted (an update or a crash) while your previous turn was running, \
                 and the turn was cut off."
            }
            Cut::Move | Cut::MoveAtBoundary => {
                "This chat moved to another machine while your previous turn was running, and the \
                 turn was cut off. The files and git state came with it, but processes you \
                 started (dev servers, watchers, background shells) did not: start again any \
                 that you still need."
            }
        }
    }
}

/// Auto mode: the tool call a takeover's snapshot says was running when the copy was taken
/// (the manifest's `openTurn.tool`). The log may have ended before the call shows in it.
///
/// Adds the call (its `name` and `args`) to a continuation's `text`, right after its opening
/// (`at` bytes in). The arguments are masked and cut as an unfinished tool's input is.
pub(super) fn tell_in_flight(text: &mut String, at: usize, name: &str, args: &str) {
    let name: String = name.chars().filter(|c| !c.is_control()).take(80).collect();
    let args: String = super::masked_scan(args).chars().take(super::MAX_TOOL_INPUT_CHARS).collect();
    let shown = if args.trim().is_empty() { String::new() } else { format!(" with input: {args}") };
    let told = format!(
        " The tool call running when the copy was taken was {name}{shown}. It may have finished, \
         partly run or not run at all."
    );
    text.insert_str(at.min(text.len()), &told);
}

#[cfg(test)]
mod stayed_tests {
    use super::Cut;

    #[test]
    fn a_move_that_did_not_happen_tells_the_turn_why() {
        let carried = format!("{} Go on.", Cut::Move.opening());
        let said = Cut::unmoved(&carried, Some("/work/big is over what a move carries")).unwrap();
        assert!(said.starts_with("This chat did not move"), "{said}");
        assert!(
            said.contains("The move ended because: /work/big is over what a move carries."),
            "{said}"
        );
        assert!(said.ends_with(" Go on."), "{said}");
        // No reason given: the words are the ones a stayed turn always had.
        let plain = Cut::unmoved(&carried, None).unwrap();
        assert!(!plain.contains("The move ended because"), "{plain}");
        assert_eq!(Cut::unmoved("another turn", Some("x")), None);
    }
}
