//! Why a sidebar change was refused or failed, in plain words: the one copy of this text. The app asks for
//! it by code ([`change_failure_text`], FFI op `sidebar_change_failure`).

use super::Refusal;

impl Refusal {
    /// Why the person's own change was refused, in plain words: the one copy of this
    /// text. The app shows it only for a change the person made (a drag, a key, a menu);
    /// a change nobody here asked for (auto-archive, an agent, a sync, a replay) is
    /// logged with its code and shows nothing ([`change_failure_text`]).
    pub fn text(self) -> &'static str {
        match self {
            Refusal::UnknownSection => "That section is no longer in the sidebar.",
            Refusal::UnknownItem => "That item is no longer in the sidebar.",
            Refusal::DuplicateId => "That item is already in the sidebar.",
            Refusal::DuplicateRef => "That workspace is already in the sidebar.",
            Refusal::CrossMachine => "Workspaces stay on their machine.",
            Refusal::ProviderOwned => "An app fills this section.",
            Refusal::Nesting => "A group can’t go inside itself or nest more than 16 deep.",
            Refusal::InvalidTarget => "The place it was dropped is gone.",
            Refusal::MachineRequired => "A machine’s section can’t be removed.",
            Refusal::NoMachine => "Its machine is no longer in the sidebar.",
            Refusal::InvalidTitle => "A name needs 1 to 80 characters.",
            Refusal::InvalidValue => "The sidebar doesn’t take that setting.",
            Refusal::Pinned => {
                "Pinned workspaces stay pinned. Use Pin or Unpin in the workspace’s menu."
            }
            Refusal::Archived => {
                "Archived workspaces stay archived, at the end of a list or group. To place one here, \
                 use Unarchive in the workspace’s menu first."
            }
        }
    }
}

/// A sidebar change that failed without a reducer refusal: the daemon did not
/// answer after the quiet retries (`no_answer`), the sidebar document is not
/// served (`unavailable`), or it failed another way (`failed`).
pub const CHANGE_FAILURES: [&str; 3] = ["no_answer", "unavailable", "failed"];

/// The text for a failed sidebar change: a reducer refusal code's
/// [`Refusal::text`], or one of [`CHANGE_FAILURES`]; any other code is `failed`.
pub fn change_failure_text(code: &str) -> &'static str {
    if let Some(refusal) = Refusal::from_code(code) {
        return refusal.text();
    }
    match code {
        "no_answer" => "cmux didn’t answer, so the sidebar shows what it last saved.",
        "unavailable" => "The sidebar can’t move items until cmux finishes connecting.",
        _ => "cmux couldn’t save this change, so the item went back.",
    }
}
