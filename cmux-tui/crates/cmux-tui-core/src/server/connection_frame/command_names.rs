//! The wire name of every legacy command, as serde spells it (`Command` has
//! `rename_all = "kebab-case"`): the word a request's `cmd` field carries. The request
//! counters use it as a row name (`diagnostics/command_stats.rs`), so that a row never has
//! a byte of a request in it. A new `Command` variant does not compile until it has a line
//! here.

use super::super::Command;
use crate::diagnostics::ClientKind;

impl Command {
    /// The kind a `set-client-info` request declares, as one of the request counters' own
    /// words (`diagnostics/command_stats.rs`); the client's word itself is not kept there.
    pub(super) fn declared_kind(&self) -> Option<ClientKind> {
        match self {
            Self::SetClientInfo { kind: Some(kind), .. } => Some(ClientKind::declared(kind)),
            _ => None,
        }
    }

    pub(in crate::server) const fn wire_name(&self) -> &'static str {
        match self {
            Self::Identify { .. } => "identify",
            Self::BrowserHostProvider => "browser-host-provider",
            Self::RemoteHostStatus => "remote-host-status",
            Self::RemoteHostCall { .. } => "remote-host-call",
            Self::RemoteHostConfig { .. } => "remote-host-config",
            Self::RemoteHostApp => "remote-host-app",
            Self::DeviceSetup { .. } => "device-setup",
            Self::ComputerUseEndpoint => "computer-use-endpoint",
            Self::ComputerUseConfig { .. } => "computer-use-config",
            Self::ComputerUseApprovals { .. } => "computer-use-approvals",
            Self::SubscribeActivity => "subscribe-activity",
            Self::UrlOpenSubscribe { .. } => "url-open-subscribe",
            Self::UrlOpen { .. } => "url-open",
            Self::ChiefInspect(..) => "chief-inspect",
            Self::ChiefWork { .. } => "chief-work",
            Self::UrlOpenClaim { .. } => "url-open-claim",
            Self::UrlOpenResult { .. } => "url-open-result",
            Self::OfferLinkToPhone { .. } => "offer-link-to-phone",
            Self::TerminalClipboardSubscribe { .. } => "terminal-clipboard-subscribe",
            Self::TerminalClipboardReply { .. } => "terminal-clipboard-reply",
            Self::PasteImage { .. } => "paste-image",
            Self::ServerStats { .. } => "server-stats",
            Self::ProcessCensus => "process-census",
            Self::LiveAuto(_) => "live-auto",
            Self::SetTerminalCommandHistory(..) => "set-terminal-command-history",
            Self::ListTerminalCommands(..) => "list-terminal-commands",
            Self::DeleteTerminalCommands(..) => "delete-terminal-commands",
            Self::ShutdownDaemon { .. } => "shutdown-daemon",
            Self::Ping => "ping",
            Self::SetClientInfo { .. } => "set-client-info",
            Self::ListClients => "list-clients",
            Self::MachineUsage => "machine-usage",
            Self::MachineListeningTcp => "machine-listening-tcp",
            Self::RegisterBrowserProvider { .. } => "register-browser-provider",
            Self::GetBrowserProvider => "get-browser-provider",
            Self::UnregisterBrowserProvider => "unregister-browser-provider",
            Self::ListTerminals => "list-terminals",
            Self::TerminalEvents { .. } => "terminal-events",
            Self::SetClientSizing { .. } => "set-client-sizing",
            Self::PairingResponse { .. } => "pairing-response",
            Self::DetachClient { .. } => "detach-client",
            Self::ReattachView { .. } => "reattach-view",
            Self::SetSizePolicy { .. } => "set-size-policy",
            Self::SetSizeCounts { .. } => "set-size-counts",
            Self::GetSizeState { .. } => "get-size-state",
            Self::GetHostSizePolicy { .. } => "get-host-size-policy",
            Self::SetHostSizePolicy { .. } => "set-host-size-policy",
            Self::NoteSizeActivity { .. } => "note-size-activity",
            Self::ReloadConfig => "reload-config",
            Self::SetWindowTitle { .. } => "set-window-title",
            Self::ClearWindowTitle => "clear-window-title",
            Self::ListWorkspaces { .. } => "list-workspaces",
            Self::GetFrontendProjection { .. } => "get-frontend-projection",
            Self::PutFrontendProjection { .. } => "put-frontend-projection",
            Self::FlushLaunchSnapshot => "flush-launch-snapshot",
            Self::JournalFrontendEvent { .. } => "journal-frontend-event",
            Self::ExportLayout { .. } => "export-layout",
            Self::ApplyLayout { .. } => "apply-layout",
            Self::Send(..) => "send",
            Self::CancelCreatingInput { .. } => "cancel-creating-input",
            Self::ReadScreen { .. } => "read-screen",
            Self::ClearHistory { .. } => "clear-history",
            Self::ReadScrollback { .. } => "read-scrollback",
            Self::TerminalFind { .. } => "terminal-find",
            Self::SidebarPlugin { .. } => "sidebar-plugin",
            Self::WaitFor { .. } => "wait-for",
            Self::ShellRun(..) => "shell-run",
            Self::ShellRead(..) => "shell-read",
            Self::ShellStop(..) => "shell-stop",
            Self::Run { .. } => "run",
            Self::CreateSurfaceWithReceipt(..) => "create-surface-with-receipt",
            Self::SendKey { .. } => "send-key",
            Self::Copy { .. } => "copy",
            Self::Ids { .. } => "ids",
            Self::Notify { .. } => "notify",
            Self::ListAgents { .. } => "list-agents",
            Self::ReportAgent { .. } => "report-agent",
            Self::VtState { .. } => "vt-state",
            Self::MintTerminalRenderer { .. } => "mint-terminal-renderer",
            Self::MintTerminalRendererByTerminal { .. } => "mint-terminal-renderer-by-terminal",
            Self::ResolveTerminal { .. } => "resolve-terminal",
            Self::CloseTerminal { .. } => "close-terminal",
            Self::SetTerminalIdlePolicy { .. } => "set-terminal-idle-policy",
            Self::SetTerminalKeep { .. } => "set-terminal-keep",
            Self::SetTerminalTailPin { .. } => "set-terminal-tail-pin",
            Self::TerminalResumeCommand { .. } => "terminal-resume-command",
            Self::ProgramResumeRecords { .. } => "program-resume-records",
            Self::TerminalLastCommand { .. } => "terminal-last-command",
            Self::TerminalCommandContext { .. } => "terminal-command-context",
            Self::NewTab { .. } => "new-tab",
            Self::NewConversationTab(..) => "new-conversation-tab",
            Self::BindConversationTabSession(..) => "bind-conversation-tab-session",
            Self::NewFrontendBrowserTab(..) => "new-frontend-browser-tab",
            Self::RestartTab(..) => "restart-tab",
            Self::ParkTabs(..) => "park-tabs",
            Self::UpdateFrontendBrowserTab(..) => "update-frontend-browser-tab",
            Self::SetFrontendBrowserHistory(..) => "set-frontend-browser-history",
            Self::GetFrontendBrowserHistory(..) => "get-frontend-browser-history",
            Self::NewRemoteTerminalTab(..) => "new-remote-terminal-tab",
            Self::UpdateRemoteTerminalTab(..) => "update-remote-terminal-tab",
            Self::RemoteTerminalSnapshot(..) => "remote-terminal-snapshot",
            Self::NewBrowserTab { .. } => "new-browser-tab",
            Self::SetCellPixels { .. } => "set-cell-pixels",
            Self::GetCellPixels => "get-cell-pixels",
            Self::BrowserFramePresented { .. } => "browser-frame-presented",
            Self::BrowserMouse { .. } => "browser-mouse",
            Self::BrowserMouseGuarded { .. } => "browser-mouse-guarded",
            Self::BrowserWheel { .. } => "browser-wheel",
            Self::BrowserWheelGuarded { .. } => "browser-wheel-guarded",
            Self::BrowserKey { .. } => "browser-key",
            Self::BrowserKeyPress { .. } => "browser-key-press",
            Self::BrowserInsertText { .. } => "browser-insert-text",
            Self::BrowserNavigate { .. } => "browser-navigate",
            Self::BrowserBack { .. } => "browser-back",
            Self::BrowserForward { .. } => "browser-forward",
            Self::BrowserReload { .. } => "browser-reload",
            Self::BrowserActivate { .. } => "browser-activate",
            Self::NewWorkspace { .. } => "new-workspace",
            Self::CreateWorkspace { .. } => "create-workspace",
            Self::CreateTerminal { .. } => "create-terminal",
            Self::NewScreen(..) => "new-screen",
            Self::SetScreenMetadata { .. } => "set-screen-metadata",
            Self::SetScreenPinned { .. } => "set-screen-pinned",
            Self::MoveScreen { .. } => "move-screen",
            Self::CreateScreenGroup { .. } => "create-screen-group",
            Self::UpdateScreenGroup { .. } => "update-screen-group",
            Self::AddScreensToScreenGroup { .. } => "add-screens-to-screen-group",
            Self::RemoveScreensFromScreenGroup { .. } => "remove-screens-from-screen-group",
            Self::MoveScreenGroup { .. } => "move-screen-group",
            Self::UngroupScreenGroup { .. } => "ungroup-screen-group",
            Self::CloseScreenGroup { .. } => "close-screen-group",
            Self::ListSavedScreenGroups => "list-saved-screen-groups",
            Self::SaveScreenGroup { .. } => "save-screen-group",
            Self::UnsaveScreenGroup { .. } => "unsave-screen-group",
            Self::DeleteSavedScreenGroup { .. } => "delete-saved-screen-group",
            Self::ReopenSavedScreenGroup { .. } => "reopen-saved-screen-group",
            Self::NewPane { .. } => "new-pane",
            Self::NewPaneRight(..) => "new-pane-right",
            Self::Split(..) => "split",
            Self::SetRatio { .. } => "set-ratio",
            Self::SetSplitRatio { .. } => "set-split-ratio",
            Self::SetDividerVisible { .. } => "set-divider-visible",
            Self::SetViewportPaneWidth { .. } => "set-viewport-pane-width",
            Self::SetLayoutSizes { .. } => "set-layout-sizes",
            Self::SetColumnDock { .. } => "set-column-dock",
            Self::UndoLayout { .. } => "undo-layout",
            Self::PaneNeighbor { .. } => "pane-neighbor",
            Self::FocusDirection { .. } => "focus-direction",
            Self::SwapPane { .. } => "swap-pane",
            Self::ZoomPane { .. } => "zoom-pane",
            Self::ProcessInfo { .. } => "process-info",
            Self::TerminalPorts { .. } => "terminal-ports",
            Self::TerminalResources { .. } => "terminal-resources",
            Self::MoveTerminal { .. } => "move-terminal",
            Self::MoveTab { .. } => "move-tab",
            Self::ListTabGroups => "list-tab-groups",
            Self::CreateTabGroup { .. } => "create-tab-group",
            Self::UpdateTabGroup { .. } => "update-tab-group",
            Self::AddTabsToTabGroup { .. } => "add-tabs-to-tab-group",
            Self::RemoveTabsFromTabGroup { .. } => "remove-tabs-from-tab-group",
            Self::MoveTabGroup { .. } => "move-tab-group",
            Self::MoveTabGroupToSplit { .. } => "move-tab-group-to-split",
            Self::MoveTabGroupToColumn { .. } => "move-tab-group-to-column",
            Self::MoveTabGroupToNewWorkspace { .. } => "move-tab-group-to-new-workspace",
            Self::UngroupTabGroup { .. } => "ungroup-tab-group",
            Self::CloseTabGroup { .. } => "close-tab-group",
            Self::ListSavedTabGroups => "list-saved-tab-groups",
            Self::SaveTabGroup { .. } => "save-tab-group",
            Self::UnsaveTabGroup { .. } => "unsave-tab-group",
            Self::DeleteSavedTabGroup { .. } => "delete-saved-tab-group",
            Self::ReopenSavedTabGroup { .. } => "reopen-saved-tab-group",
            Self::AckTabNotifications { .. } => "ack-tab-notifications",
            Self::ListNotifications { .. } => "list-notifications",
            Self::RecordNotificationDelivery { .. } => "record-notification-delivery",
            Self::SetTabPinned { .. } => "set-tab-pinned",
            Self::MoveTabToWorkspace { .. } => "move-tab-to-workspace",
            Self::MoveTabToSplit { .. } => "move-tab-to-split",
            Self::MoveTabToColumn(..) => "move-tab-to-column",
            Self::NewRow(..) => "new-row",
            Self::SetRowHeights(..) => "set-row-heights",
            Self::FloatPane(..) => "float-pane",
            Self::QuickTerminal(..) => "quick-terminal",
            Self::MoveColumn(..) => "move-column",
            Self::MoveTabToNewWorkspace { .. } => "move-tab-to-new-workspace",
            Self::MoveWorkspace { .. } => "move-workspace",
            Self::SetWorkspaceMetadata { .. } => "set-workspace-metadata",
            Self::ListPersonal => "list-personal",
            Self::CreateBrowserProfile(..) => "create-browser-profile",
            Self::UpdateBrowserProfile(..) => "update-browser-profile",
            Self::MoveBrowserProfile(..) => "move-browser-profile",
            Self::DeleteBrowserProfile(..) => "delete-browser-profile",
            Self::ListBookmarks(..) => "list-bookmarks",
            Self::CreateBookmark(..) => "create-bookmark",
            Self::UpdateBookmark(..) => "update-bookmark",
            Self::MoveBookmark(..) => "move-bookmark",
            Self::DeleteBookmark(..) => "delete-bookmark",
            Self::ImportBookmarks(..) => "import-bookmarks",
            Self::FeedLocalList(..) => "feed-local-list",
            Self::FeedLocalRead(..) => "feed-local-read",
            Self::FeedLocalHandoffBegin(..) => "feed-local-handoff-begin",
            Self::FeedLocalHandoffAbort(..) => "feed-local-handoff-abort",
            Self::FeedLocalHandoffDone(..) => "feed-local-handoff-done",
            Self::PutBlob(..) => "put-blob",
            Self::GetBlob(..) => "get-blob",
            Self::ConversationList => "conversation-list",
            Self::ConversationCreate(..) => "conversation-create",
            Self::ConversationSnapshot(..) => "conversation-snapshot",
            Self::ConversationHistory(..) => "conversation-history",
            Self::ConversationThread(..) => "conversation-thread",
            Self::ConversationLinkResolve(..) => "conversation-link-resolve",
            Self::ConversationInboxOp(..) => "conversation-inbox-op",
            Self::ConversationScheduledList(..) => "conversation-scheduled-list",
            Self::ConversationScheduledOp(..) => "conversation-scheduled-op",
            Self::HomeInbox(..) => "home-inbox",
            Self::ConversationSearch(..) => "conversation-search",
            Self::HistorySearch(..) => "history-search",
            Self::ConversationOp(..) => "conversation-op",
            Self::ConversationTyping(..) => "conversation-typing",
            Self::ConversationDraft(..) => "conversation-draft",
            Self::ConversationBind(..) => "conversation-bind",
            Self::ConversationAgentToken(..) => "conversation-agent-token",
            Self::CloudSessionSet(..) => "cloud-session-set",
            Self::CloudSessionClear => "cloud-session-clear",
            Self::CloudSessionStatus => "cloud-session-status",
            Self::CloudHostReplicaSet(..) => "cloud-host-replica-set",
            Self::CloudHostReplicaClear(..) => "cloud-host-replica-clear",
            Self::CloudHostReplicaStatus => "cloud-host-replica-status",
            Self::PageCredential(..) => "page-credential",
            Self::WsListen(..) => "ws-listen",
            Self::CloudInboxList(..) => "cloud-inbox-list",
            Self::CloudRequestsList(..) => "cloud-requests-list",
            Self::CloudSelfhostInfo(..) => "cloud-selfhost-info",
            Self::CloudEnvironment(..) => "cloud-environment",
            Self::VaultEnv(..) => "vault-env",
            Self::CloudConversationSnapshot(..) => "cloud-conversation-snapshot",
            Self::CloudConversationHistory(..) => "cloud-conversation-history",
            Self::CloudConversationThread(..) => "cloud-conversation-thread",
            Self::CloudConversationRuns(..) => "cloud-conversation-runs",
            Self::CloudConversationRun(..) => "cloud-conversation-run",
            Self::CloudParticipantAvatarGet(..) => "cloud-participant-avatar-get",
            Self::CloudConversationOp(..) => "cloud-conversation-op",
            Self::CloudInboxOp(..) => "cloud-inbox-op",
            Self::CloudInboxSubscribe => "cloud-inbox-subscribe",
            Self::CloudInboxUnsubscribe => "cloud-inbox-unsubscribe",
            Self::CloudConversationSubscribe(..) => "cloud-conversation-subscribe",
            Self::CloudConversationUnsubscribe(..) => "cloud-conversation-unsubscribe",
            Self::CloudConversationLive(..) => "cloud-conversation-live",
            Self::CloudConversationTyping(..) => "cloud-conversation-typing",
            Self::CloudConversationPresence(..) => "cloud-conversation-presence",
            Self::CloudMuxSubscribe(..) => "cloud-mux-subscribe",
            Self::CloudMuxUnsubscribe(..) => "cloud-mux-unsubscribe",
            Self::CloudMuxAck(..) => "cloud-mux-ack",
            Self::ConversationAttachmentUpload(..) => "conversation-attachment-upload",
            Self::ConversationAttachmentRead(..) => "conversation-attachment-read",
            Self::ConversationAttachmentLink(..) => "conversation-attachment-link",
            Self::CloudAttachmentUpload(..) => "cloud-attachment-upload",
            Self::CloudAttachmentRead(..) => "cloud-attachment-read",
            Self::CloudAttachmentLink(..) => "cloud-attachment-link",
            Self::ConversationRunAppend(..) => "conversation-run-append",
            Self::ConversationRuns(..) => "conversation-runs",
            Self::ConversationRun(..) => "conversation-run",
            Self::ConversationLivePublish(..) => "conversation-live-publish",
            Self::ConversationLive(..) => "conversation-live",
            Self::ConversationImport(..) => "conversation-import",
            Self::CreateProfile { .. } => "create-profile",
            Self::UpdateProfile { .. } => "update-profile",
            Self::MoveProfile { .. } => "move-profile",
            Self::DeleteProfile { .. } => "delete-profile",
            Self::SetProfileFollows { .. } => "set-profile-follows",
            Self::PinWorkspace { .. } => "pin-workspace",
            Self::UnpinWorkspace { .. } => "unpin-workspace",
            Self::PutSession { .. } => "put-session",
            Self::ForgetSession { .. } => "forget-session",
            Self::SetSessionIcon(..) => "set-session-icon",
            Self::ImportSessionOrganization { .. } => "import-session-organization",
            Self::CreatePersonalGroup { .. } => "create-personal-group",
            Self::UpdatePersonalGroup { .. } => "update-personal-group",
            Self::DeletePersonalGroup { .. } => "delete-personal-group",
            Self::MovePersonalGroup { .. } => "move-personal-group",
            Self::SetPersonalWorkspace { .. } => "set-personal-workspace",
            Self::SetPersonalTerminal { .. } => "set-personal-terminal",
            Self::ListWorkspaceGroups => "list-workspace-groups",
            Self::CreateWorkspaceGroup { .. } => "create-workspace-group",
            Self::UpdateWorkspaceGroup { .. } => "update-workspace-group",
            Self::DeleteWorkspaceGroup { .. } => "delete-workspace-group",
            Self::MoveWorkspaceGroup { .. } => "move-workspace-group",
            Self::MoveWorkspaceToGroup { .. } => "move-workspace-to-group",
            Self::SetDefaultColors { .. } => "set-default-colors",
            Self::CloseSurface { .. } => "close-surface",
            Self::CloseTabs { .. } => "close-tabs",
            Self::ClosePane { .. } => "close-pane",
            Self::CloseScreen { .. } => "close-screen",
            Self::CloseWorkspace { .. } => "close-workspace",
            Self::MarkWorkspacesProviderManaged { .. } => "mark-workspaces-provider-managed",
            Self::CloseProviderManagedWorkspace { .. } => "close-provider-managed-workspace",
            Self::RenamePane { .. } => "rename-pane",
            Self::RenameSurface { .. } => "rename-surface",
            Self::RenameScreen { .. } => "rename-screen",
            Self::RenameWorkspace { .. } => "rename-workspace",
            Self::ReleaseWorkspaceNames { .. } => "release-workspace-names",
            Self::RenameProviderManagedWorkspace { .. } => "rename-provider-managed-workspace",
            Self::ResizeSurface { .. } => "resize-surface",
            Self::ResizeAttachedView { .. } => "resize-attached-view",
            Self::ReleaseSurfaceSize { .. } => "release-surface-size",
            Self::ReleaseAttachedViewSize { .. } => "release-attached-view-size",
            Self::DetachAttachedView { .. } => "detach-attached-view",
            Self::FocusPane { .. } => "focus-pane",
            Self::SelectTab { .. } => "select-tab",
            Self::SelectScreen { .. } => "select-screen",
            Self::SelectWorkspace { .. } => "select-workspace",
            Self::ReportFocus { .. } => "report-focus",
            Self::ClientFocus { .. } => "client-focus",
            Self::Subscribe { .. } => "subscribe",
            Self::AttachSurface { .. } => "attach-surface",
            Self::SnapshotRequest(..) => "snapshot-request",
            Self::SetAttachVisibility(..) => "set-attach-visibility",
            Self::TerminalHistory(..) => "terminal-history",
            Self::TerminalReadRange(..) => "terminal-read-range",
            Self::ScrollSurface { .. } => "scroll-surface",
        }
    }

    /// Whether a successful legacy command reply should wait on the connection's
    /// subscribe event barrier so its emitted tree/layout/tab/state events precede
    /// the reply on the wire.
    ///
    /// Excludes read-only queries, stream/subscription setup, latency-sensitive
    /// terminal/browser input & resize/scroll, and daemon shutdown.
    pub(in crate::server) const fn needs_event_barrier(&self) -> bool {
        !matches!(
            self,
            Self::Identify { .. }
                | Self::BrowserHostProvider
                | Self::RemoteHostStatus
                | Self::RemoteHostApp
                | Self::ComputerUseEndpoint
                | Self::SubscribeActivity
                | Self::UrlOpenSubscribe { .. }
                | Self::ChiefInspect(..)
                | Self::TerminalClipboardSubscribe { .. }
                | Self::PasteImage { .. }
                | Self::ServerStats { .. }
                | Self::ProcessCensus
                | Self::ListTerminalCommands(..)
                | Self::ShutdownDaemon { .. }
                | Self::Ping
                | Self::ListClients
                | Self::MachineUsage
                | Self::MachineListeningTcp
                | Self::GetBrowserProvider
                | Self::ListTerminals
                | Self::TerminalEvents { .. }
                | Self::SetClientSizing { .. }
                | Self::SetSizePolicy { .. }
                | Self::SetSizeCounts { .. }
                | Self::GetSizeState { .. }
                | Self::GetHostSizePolicy { .. }
                | Self::NoteSizeActivity { .. }
                | Self::ListWorkspaces { .. }
                | Self::GetFrontendProjection { .. }
                | Self::FlushLaunchSnapshot
                | Self::ExportLayout { .. }
                | Self::Send(..)
                | Self::CancelCreatingInput { .. }
                | Self::ReadScreen { .. }
                | Self::ClearHistory { .. }
                | Self::ReadScrollback { .. }
                | Self::TerminalFind { .. }
                | Self::WaitFor { .. }
                | Self::ShellRead(..)
                | Self::SendKey { .. }
                | Self::Copy { .. }
                | Self::Ids { .. }
                | Self::ListAgents { .. }
                | Self::VtState { .. }
                | Self::MintTerminalRenderer { .. }
                | Self::MintTerminalRendererByTerminal { .. }
                | Self::ResolveTerminal { .. }
                | Self::TerminalResumeCommand { .. }
                | Self::ProgramResumeRecords { .. }
                | Self::TerminalLastCommand { .. }
                | Self::TerminalCommandContext { .. }
                | Self::GetFrontendBrowserHistory(..)
                | Self::RemoteTerminalSnapshot(..)
                | Self::SetCellPixels { .. }
                | Self::GetCellPixels
                | Self::BrowserFramePresented { .. }
                | Self::BrowserMouse { .. }
                | Self::BrowserMouseGuarded { .. }
                | Self::BrowserWheel { .. }
                | Self::BrowserWheelGuarded { .. }
                | Self::BrowserKey { .. }
                | Self::BrowserKeyPress { .. }
                | Self::BrowserInsertText { .. }
                | Self::ListSavedScreenGroups
                | Self::PaneNeighbor { .. }
                | Self::ProcessInfo { .. }
                | Self::TerminalPorts { .. }
                | Self::TerminalResources { .. }
                | Self::ListTabGroups
                | Self::ListSavedTabGroups
                | Self::ListNotifications { .. }
                | Self::ListPersonal
                | Self::ListBookmarks(..)
                | Self::FeedLocalList(..)
                | Self::FeedLocalRead(..)
                | Self::GetBlob(..)
                | Self::ConversationList
                | Self::ConversationSnapshot(..)
                | Self::ConversationHistory(..)
                | Self::ConversationThread(..)
                | Self::ConversationLinkResolve(..)
                | Self::ConversationScheduledList(..)
                | Self::HomeInbox(..)
                | Self::ConversationSearch(..)
                | Self::HistorySearch(..)
                | Self::ConversationTyping(..)
                | Self::CloudSessionStatus
                | Self::CloudHostReplicaStatus
                | Self::WsListen(..)
                | Self::CloudInboxList(..)
                | Self::CloudRequestsList(..)
                | Self::CloudSelfhostInfo(..)
                | Self::CloudEnvironment(..)
                | Self::VaultEnv(..)
                | Self::CloudConversationSnapshot(..)
                | Self::CloudConversationHistory(..)
                | Self::CloudConversationThread(..)
                | Self::CloudConversationRuns(..)
                | Self::CloudConversationRun(..)
                | Self::CloudParticipantAvatarGet(..)
                | Self::CloudInboxSubscribe
                | Self::CloudInboxUnsubscribe
                | Self::CloudConversationSubscribe(..)
                | Self::CloudConversationUnsubscribe(..)
                | Self::CloudConversationLive(..)
                | Self::CloudConversationTyping(..)
                | Self::CloudConversationPresence(..)
                | Self::CloudMuxSubscribe(..)
                | Self::CloudMuxUnsubscribe(..)
                | Self::CloudMuxAck(..)
                | Self::ConversationAttachmentRead(..)
                | Self::ConversationAttachmentLink(..)
                | Self::CloudAttachmentRead(..)
                | Self::CloudAttachmentLink(..)
                | Self::ConversationRuns(..)
                | Self::ConversationRun(..)
                | Self::ConversationLive(..)
                | Self::ListWorkspaceGroups
                | Self::ResizeSurface { .. }
                | Self::ResizeAttachedView { .. }
                | Self::ReleaseSurfaceSize { .. }
                | Self::ReleaseAttachedViewSize { .. }
                | Self::DetachAttachedView { .. }
                | Self::Subscribe { .. }
                | Self::AttachSurface { .. }
                | Self::SnapshotRequest(..)
                | Self::SetAttachVisibility(..)
                | Self::TerminalHistory(..)
                | Self::TerminalReadRange(..)
                | Self::ScrollSurface { .. }
        )
    }
}
