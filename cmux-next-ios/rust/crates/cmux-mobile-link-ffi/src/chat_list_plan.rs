//! How the phone reads a Mac's chat list on connect, decided here so the app only applies it
//! (Leo, 2026-12-01: "why not just have recency for workspaces/chats? like no more than a dozen
//! or so, but regardless, load fast").
//!
//! Before: every connect read the newest 100 chats, then every other chat in pages of 500 until
//! the list was whole, a megabyte a thousand chats. A Mac with about 10,000 chats sent about
//! 30 MB on each first connect, and again after every reconnect that came before the read
//! finished. Recent first: a connect reads the newest dozen and is ready on them. Older chats are
//! read only when something asks for them: the person scrolls or searches, a notification or a
//! terminal tab names a chat not yet read. The read resumes from where the last one stopped. Open
//! asks in older chats come by their own small read (`pendingOnly`), so none waits on the list.

/// Rows of the first page with recent first: about a screen of chats.
pub const RECENT_ROWS: u32 = 12;
/// Rows of the first page as before.
pub const FIRST_ROWS: u32 = 100;
/// Rows of each later page.
pub const LATER_ROWS: u32 = 500;

/// How a connect reads the chat list.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct ChatListPlan {
    /// Rows of the first page, the one the phone is ready on.
    pub first_rows: u32,
    /// Rows of each later page.
    pub later_rows: u32,
    /// Older pages are read only when asked for, not after every connect.
    pub rest_on_demand: bool,
    /// Asks open in chats past the first page come by `pendingOnly`, not by the list.
    pub pending_by_filter: bool,
}

/// The plan with recent first on or off.
#[uniffi::export]
pub fn chat_list_plan(recent_first: bool) -> ChatListPlan {
    if recent_first {
        ChatListPlan {
            first_rows: RECENT_ROWS,
            later_rows: LATER_ROWS,
            rest_on_demand: true,
            pending_by_filter: true,
        }
    } else {
        ChatListPlan {
            first_rows: FIRST_ROWS,
            later_rows: LATER_ROWS,
            rest_on_demand: false,
            pending_by_filter: false,
        }
    }
}

/// Whether recent first is on for a build with this bundle id, when the person set nothing: on
/// for the internal TestFlight build and development builds, off for the App Store until a real
/// phone test passes.
#[uniffi::export]
pub fn chat_list_recent_first_default(bundle_id: String) -> bool {
    bundle_id != "com.cmux.app"
}

/// Whether to read the older pages now: never when the list is whole; at once without recent
/// first (as before); with it, only when something asked for them.
#[uniffi::export]
pub fn chat_list_reads_rest(plan: ChatListPlan, whole: bool, asked: bool) -> bool {
    !whole && (!plan.rest_on_demand || asked)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recent_first_is_ready_on_a_dozen_and_reads_the_rest_only_when_asked() {
        let plan = chat_list_plan(true);
        assert_eq!(plan.first_rows, 12);
        assert!(!chat_list_reads_rest(plan, false, false), "no older page unasked");
        assert!(chat_list_reads_rest(plan, false, true));
        assert!(!chat_list_reads_rest(plan, true, true), "a whole list reads nothing more");
        assert!(plan.pending_by_filter);
    }

    #[test]
    fn off_reads_as_before() {
        let plan = chat_list_plan(false);
        assert_eq!((plan.first_rows, plan.later_rows), (100, 500));
        assert!(chat_list_reads_rest(plan, false, false));
        assert!(!plan.pending_by_filter);
    }

    #[test]
    fn on_for_testflight_and_development_off_for_the_app_store() {
        assert!(chat_list_recent_first_default("dev.cmux.app.internal".into()));
        assert!(chat_list_recent_first_default("dev.cmux.app.dev".into()));
        assert!(!chat_list_recent_first_default("com.cmux.app".into()));
    }
}
