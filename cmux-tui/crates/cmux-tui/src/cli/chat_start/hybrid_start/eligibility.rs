//! Whether the first turn of a Cloud chat can safely run locally before the move.

use super::Start;

pub(super) fn can_start_here(start: &Start, attach: bool) -> bool {
    start.prompt.is_some()
        // A local start followed by a move cannot carry a pinned privacy and billing route.
        && start.inference_mode.is_none()
        && start.environment.is_none()
        && start.from_folder.is_none()
        && !start.no_folder
        && start.cwd.is_none()
        && start.repo.is_none()
        && (attach || start.attach.is_empty())
        && !start.wait
        && start.timeout.is_none()
        && !start.allow_large
        && !start.timings
        // The Cloud start's own: a chat started here first would drop them.
        && start.account.is_none()
        && !start.make_room
        && !start.no_focus
        && !start.force
}
