//! The class of every resource operation (read, mutation, stream open,
//! connection control), as the catalog states it.

use super::{OperationClass, ResourceOperation};

impl ResourceOperation {
    pub const fn class(self) -> OperationClass {
        if matches!(
            self,
            Self::SessionEvents
                | Self::SessionJournalSubscribe
                | Self::ConversationEvents
                | Self::TerminalAttach
                | Self::BrowserAttach
                | Self::SidebarViewAttach
        ) {
            OperationClass::StreamOpen
        } else if matches!(
            self,
            Self::RequestCancel
                | Self::StreamCancel
                | Self::OriginConfirmationIssue
                | Self::ClientMetadataUpdate
                | Self::ClientSizingSet
                | Self::ClientSizingRelease
                | Self::ClientCellPixelsSet
                | Self::ClientDetach
                | Self::TerminalRendererGrantCreate
                | Self::TerminalViewerResize
                | Self::TerminalViewerRelease
                | Self::BrowserViewerResize
                | Self::BrowserViewerRelease
        ) {
            OperationClass::ConnectionControl
        } else if matches!(
            self,
            Self::MachineList
                | Self::MachineGet
                | Self::SessionList
                | Self::SessionGet
                | Self::SessionSnapshot
                | Self::SessionCreationResolve
                | Self::SessionPing
                | Self::SessionJournalProducerList
                | Self::SessionJournalHookList
                | Self::SessionJournalCheckpointList
                | Self::SessionJournalRestorePreview
                | Self::SessionJournalSegmentList
                | Self::ClientList
                | Self::ClientGet
                | Self::PairingRequestList
                | Self::FrontendProjectionGet
                | Self::ChiefEngineGet
                | Self::ChiefAutomationList
                | Self::ChiefProfileList
                | Self::ChiefProfileGet
                | Self::ChiefProfileAvatarGet
                | Self::ChiefProfileHistory
                | Self::ParticipantAvatarGet
                | Self::CredentialVerify
                | Self::CredentialMint
                | Self::ConversationList
                | Self::ConversationGet
                | Self::ConversationHistory
                | Self::ConversationSearch
                | Self::GitCheckpointDiff
                | Self::GitCheckpointGet
                | Self::GitCheckpointList
                | Self::GitBranches
                | Self::DiffCommentsList
                | Self::GitDiff
                | Self::GitFilesList
                | Self::GitFingerprint
                | Self::GitFilesSearch
                | Self::GitStatus
                | Self::GitWorktreeSetup
                | Self::HistoryEntriesList
                | Self::HistoryVisitSummaries
                | Self::WorkspaceList
                | Self::WorkspaceGet
                | Self::ScreenList
                | Self::ScreenGet
                | Self::ScreenLayoutExport
                | Self::PaneList
                | Self::PaneGet
                | Self::PaneNeighborGet
                | Self::TabList
                | Self::TabGet
                | Self::TerminalList
                | Self::TerminalGet
                | Self::TerminalScreenRead
                | Self::TerminalStateRead
                | Self::TerminalHistoryRead
                | Self::TerminalOutputRead
                | Self::TerminalWait
                | Self::TerminalWaitExit
                | Self::TerminalCopy
                | Self::TerminalProcessGet
                | Self::BrowserList
                | Self::BrowserGet
                | Self::NotificationList
                | Self::AgentList
                | Self::AgentMessageList
                | Self::ChatList
                | Self::SidebarViewGet
                | Self::ClosedList
                | Self::ClosedLookup
                | Self::WindowRecordList
                | Self::SettingsSchema
                | Self::SettingsList
                | Self::SettingsGet
                | Self::SettingsSnapshot
                | Self::SettingsHistory
                | Self::KeybindingsGet
                | Self::LanguagePacksEnsure
                | Self::BrowserDevicesList
                | Self::BrowserProfileList
                | Self::SidebarLayoutGet
                | Self::SidebarGet
                | Self::ProjectList
                | Self::ProjectActionsList
                | Self::PaletteUsageGet
                | Self::PaletteRank
                | Self::ThemeSchemeConvert
                | Self::ThemeSchemeExport
                | Self::ThemeSchemeFromImage
                | Self::ThemeSlotsResolve
                | Self::StashList
                | Self::ClassicImportPlan
                | Self::ConductorImportPlan
                | Self::BrowserImportRead
                | Self::CloudVmFirewallList
                | Self::CloudVmFirewallGet
                | Self::CloudVmNetworks
                | Self::CloudVmDomains
                | Self::CloudVmPublications
                | Self::CloudVmPublicationApiKeys
                | Self::CloudRunsWait
                | Self::CloudOwnerHandoffWait
                | Self::CloudOwnerHandoffs
                | Self::CloudOwnerHarnessLoginCopy
                | Self::CloudOwnerGithubApp
                | Self::CloudOwnerGithubRepos
                | Self::CloudOwnerGithubList
                | Self::CloudMachineChatAccess
                | Self::CloudMachinePersonalRead
                | Self::CloudOwnerTurns
                | Self::CloudArtifactsRead
                | Self::RoomList
                | Self::SavedTabGroupList
                | Self::ScreenGroupGet
                | Self::ScreenGroupList
                | Self::TabGroupGet
                | Self::TabGroupList
                | Self::WorkspacePlacementList
                | Self::WorkspaceGroupList
                | Self::WorkspaceLogList
                | Self::WorkspaceStatusList
                | Self::WorkspaceChecklistList
                | Self::WorkspaceAgentStartGet
        ) {
            OperationClass::Read
        } else {
            OperationClass::Mutation
        }
    }

    pub const fn is_mutation(self) -> bool {
        matches!(self.class(), OperationClass::Mutation)
    }
}
