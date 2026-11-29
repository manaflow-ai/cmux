//! The rules of the cmux NEXT window handlers, in Rust so the macOS app keeps
//! only the platform work (Leo, 2026-11-06: "ok we need to go all hands on
//! deck here. don't just do baby steps. we can just... do it"). Pure: no I/O.
//! The app reads the facts (its tab models, the settings, the daemon's
//! answers), asks here, and acts on the answer: the dialog, the toast, the
//! daemon command. Served to the app over the app FFI's JSON channel
//! (`cmux-layout-reducer-ffi`, ops `window_*`).
//!
//! - [`close`]: what closing tabs asks first (a working agent, a foreground
//!   program) and whether the close earns an undo toast.
//! - [`desktop_center`], [`desktop_attention`], [`desktop_bursts`],
//!   [`desktop_announce`]: the desktop notification rules (whether a launch
//!   uses Notification Center, a banner's category and what its actions do,
//!   the Needs you banners a mark change posts or withdraws, agent-finished
//!   bursts and VoiceOver's status line).
//! - [`tabs`]: what a new tab or pane opens and where (its kind, the browser
//!   open plan, a split's plan), tab moves, numbers, duplicates, restarts and
//!   icons; [`tabs::panes`] the pane and terminal tables; [`tabs::selection`]
//!   the strip's multi-selection and its moves; [`tabs::strip`] the strip's
//!   close, move and next-tab commands.
//! - [`chat`]: where an agent chat, a tool opened from it and a column action
//!   go (the chat dock, the strip, the column target), and the agent chat
//!   handlers' rules ([`chat::agent`]).
//! - [`targets`]: how an action finds what it acts on (the 9-is-last
//!   ordinal, the wrapping step, id-then-name lookup, the explicit target)
//!   and the refusal a handler's failure becomes.
//! - [`workspaces`]: the workspace, screen, space and group verbs' rules
//!   (bulk closes and their question, the question each destructive action
//!   asks, space defaults, description and status, screen moves).
//! - [`restore`]: which saved windows a launch makes before its front window
//!   is live (only the front one; the others follow, one per turn).
//! - [`right_column`]: what opens on the right of a pane (a split right, a
//!   split below the one pane there, or a tab), and [`subagent_panes`]: a
//!   chat's subagent panes, opened one at a time, and the focus a click owes.
//! - [`closed`]: the daemon's closed history (page rows, Cmd-Shift-T's
//!   owner) and the undo toast's expected closes, a reducer.
//! - [`auto_namer`]: workspace auto-naming's bookkeeping (one live rename
//!   per workspace, attempt numbers, retry marks) and the sidebar's held names.
//! - [`notifications`], [`history`], [`remote`], [`browser`], [`files`],
//!   [`appearance`]: the smaller handlers' tables and refusals (which unread
//!   tab a verb reads, the trail walks, the SSH machine an action names, a
//!   page fit, Picture in Picture's page, where a file or diff opens, the
//!   appearance verbs).
//! - [`notification_policy`]: what a notification does when it arrives
//!   (read on sight, ring, banner, Dock bounce, timeout, its sound and how
//!   loud), which interactions clear it, and the burst sound cooldown.
//! - [`notification_rings`]: the notification service's attention rings and
//!   reads (which panes ring, what a look or Dismiss Highlight reads, the
//!   turn-end burst, where an arriving notification goes, a banner reply's
//!   guard, a workspace mark's resend).
//! - [`notification_notices`]: the notices beside a tab's notification: a
//!   Cloud hand-off's and a sandboxed Run's banner (sound, delivery, words,
//!   what a click opens), the Needs you banners, Mark Tab Unread's toggle,
//!   the tab a pane shows, the entry blink, a finished `cmux status run` and
//!   an OSC 7501 program alert.
//! - [`launch`]: whether the launch snapshot drawn before the daemon answered
//!   is that daemon's, or stale (the launch then goes on as a bare one), and
//!   where the launch lands: the last workspace and tab, or Home.
//! - [`launch_recovery`]: how a launch follows the previous run (clean, a
//!   restart with the notice, a safe restart after a restart loop).
//! - [`keybind_route`]: which registry action a Ghostty keybind runs.
//! - [`server`]: Add Server…'s headless approval (the code and the four
//!   words) and the helper fix ledger Stop Serving reverts.
//! - [`crash_report`]: the app's crash report objects, file names and
//!   pruning, which log Show Crash Logs opens, and the restart cause line.
//! - [`cloud_pairing`]: the cloud pairing calls' Worker bodies, how their
//!   replies read, the hosts paging bound and which refusal a failure shows.
//! - [`editors`]: the code editors Open in Editor knows and which one opens
//!   a folder (the person's `editor.default`, else the first installed).
//! - [`empty_workspace`]: what happens to a workspace with no pane (its
//!   last tab closed: it closes; its terminal was lost: it gets a new one).
//! - [`update_idle`]: whether Update When Idle installs a staged app update
//!   now, or why it waits (input, a running turn, an unsent draft).
//! - [`sidebar_group_drag`]: a dragged sidebar group's drop rules (the
//!   top-level blocks of the list, the slot a card's centre takes and which
//!   slots accept it, the card's height, where a group from another window lands).
//! - [`banner`]: what a system banner says (`workspace › tab`, the state
//!   headline, the message as plain text).
//! - [`status_alerts`]: which OSC 7501 record a terminal notification was
//!   posted for, which `cmux status run`s finished and whether they notify.
//! - [`notifications_panel`]: the notifications panel's keyboard selection.
//! - [`notification_settings`]: `notifications.*` and the feed mirror in
//!   cmux.json, parsed, with each bad value's diagnostic.
//! - [`notification_keys`]: the key a machine's workspace's mute or sound
//!   rule is saved under, and the legacy bare ids a remote one still reads.
//! - [`onboarding_first_run`]: the first run's project scan ranking and
//!   folder rules, the Set Up card's launch route and Chief form, the
//!   Opacity slider's step and the classic migration's next step.
//! - [`naming`]: the names a workspace takes (from a moved tab, its front
//!   tab while no one named it, Name from Activity's prompt and reply).
//! - [`onboarding_steps`]: the onboarding window's Computer Use step (which
//!   permission is next, what Allow does, when the step is done) and its
//!   Agents step (which agents list, sign-in and install marks).
//! - [`external_open`]: what cmux does with a URL or file macOS hands it
//!   (browser tab, terminal, SSH, man page, chat picture, share link).
//! - [`onboarding`]: the onboarding tool window's footer (the primary
//!   button, Skip, Back) and Import from Browser's selection rules.

pub mod appearance;
pub mod auto_namer;
pub mod banner;
pub mod browser;
pub mod chat;
pub mod close;
pub mod closed;
pub mod cloud_pairing;
pub mod crash_report;
pub mod desktop_announce;
pub mod desktop_attention;
pub mod desktop_bursts;
pub mod desktop_center;
pub mod editors;
pub mod empty_workspace;
pub mod external_open;
pub mod files;
pub mod handlers_agentmisc;
pub mod handlers_verbs;
pub mod history;
pub mod keybind_route;
pub mod launch;
pub mod launch_recovery;
pub mod naming;
pub mod notification_keys;
pub mod notification_notices;
pub mod notification_policy;
pub mod notification_rings;
pub mod notification_settings;
pub mod notifications;
pub mod notifications_panel;
pub mod onboarding;
pub mod onboarding_first_run;
pub mod onboarding_steps;
pub mod remote;
pub mod restore;
pub mod right_column;
pub mod screen_share;
pub mod server;
pub mod sidebar_group_drag;
pub mod status_alerts;
pub mod subagent_panes;
pub mod tabs;
pub mod targets;
pub mod update_idle;
pub mod walk_split;
pub mod workspaces;
