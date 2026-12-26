#pragma once

#include <cstdint>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "cmux/raw/codec.hpp"

namespace cmux::raw {

inline constexpr std::uint32_t kMuxProtocolVersion = 12U;
inline constexpr std::string_view kProtocolIrSha256 = "b9b4b94d0e5ee1fc291a3381ebebd99bcbd7a1a74f09f4acb0ef3ca0dced140d";

struct ActivitySnapshot;
struct ActivitySubscribeResult;
enum class AgentPresenceActivity;
struct AgentRecord;
enum class AgentReportSource;
struct AgentSessionSource;
enum class AgentSource;
enum class AgentState;
struct AppliedPane;
struct ApplyLayoutResult;
struct AttachedViewOutcomeResult;
struct AttachedViewResizeResult;
struct Base64;
struct Bookmark;
struct BookmarkChangeResult;
struct BookmarkImportNode;
struct BrowserFrame;
struct BrowserHostProviderResult;
enum class BrowserProviderAuthentication;
enum class BrowserProviderHosting;
struct BrowserProviderSnapshot;
struct BrowserProviderTarget;
struct BrowserProviderUnregisterResult;
struct CellPixelFailure;
struct CellPixelResize;
struct CellPixelSurface;
struct ChiefWorkAgent;
struct ChiefWorkTask;
struct ClientInfo;
struct ClientSize;
enum class ClientTransport;
enum class CloseReason;
struct CloseSizingPolicy;
struct CloseTerminalResult;
struct CloudConversationPresenceParticipant;
struct ColorHex;
struct ColumnDock;
enum class ColumnDockEdge;
enum class ColumnDockMode;
enum class ColumnDockRole;
enum class ColumnMoveDirection;
struct ColumnPin;
enum class ColumnSide;
struct ConversationChange;
struct ConversationImportMessage;
struct ConversationMessage;
struct ConversationPart;
struct ConversationPartRef;
struct ConversationParticipant;
struct ConversationReaction;
struct ConversationReactionKind;
struct ConversationSearchHit;
struct ConversationSummary;
struct ConversationTabRecord;
struct ConversationTabSplit;
struct ConversationTextRun;
struct ConversationThreadResolution;
struct ConversationThreadState;
enum class ConversationThreadStatus;
struct ConversationThreadSummary;
struct CopyResult;
enum class CursorStyle;
struct DeadPane;
struct DeclarativeLayout;
struct DetachClientTarget;
enum class DetachReason;
struct EmptyResult;
struct ExportLayoutResult;
struct ExportedPane;
struct FloatingPane;
struct FocusDirectionResult;
enum class FrontendFocusTarget;
struct FrontendJournalEvent;
struct FrontendProjection;
struct GetCellPixelsResult;
struct GetHostSizePolicyResult;
struct GetSizeStateResult;
struct GuestUrlAcknowledgeResult;
struct GuestUrlClaimResult;
struct GuestUrlOpenResult;
struct GuestUrlSubscribeResult;
struct HistorySearchHit;
struct HistorySearchRange;
enum class HomeChiefState;
enum class HomeInboxKind;
struct HomeInboxRow;
enum class HostSizeMode;
struct HostSizePolicy;
struct HostSizePolicyRequest;
struct Id;
struct IdMapping;
struct IdentifyRestore;
struct IdentifyResult;
struct IdsResult;
struct JsonValue;
struct KittyGraphicsState;
struct KittyImageAlias;
struct Layout;
struct LayoutColumnNode;
struct LayoutRowNode;
struct LayoutSizePaneWidth;
struct LayoutSizeSplitRatio;
struct LayoutSizeValue;
struct LayoutUndoConfirmationRequired;
struct LayoutUndoResult;
struct LayoutUndoUndone;
struct ListAgentsResult;
struct ListPersonalKnown;
struct ListTerminalsResult;
struct ListWorkspacesHave;
struct ListWorkspacesKnown;
struct ListWorkspacesSince;
struct ListWorkspacesSnapshot;
struct LivePane;
struct MachineListeningTcpResult;
struct MachinePlatform;
struct MachineUsage;
struct MachineUsageResult;
struct MintTerminalRendererResult;
struct MoveTerminalResult;
enum class NameSource;
struct NewRowResult;
struct NoteSizeActivityResult;
enum class NotificationLevel;
struct NotificationMarker;
enum class NotificationSource;
struct NotifyResult;
struct Pane;
enum class PaneDirection;
enum class PaneKind;
struct PaneNeighborResult;
struct PaneRef;
struct PaneSurfaceResult;
struct PhoneLinkOfferResult;
struct PingResult;
struct ProcessInfoResult;
struct ProgramResumeRecord;
struct ProgramResumeRecordsResult;
enum class ProgramStatusState;
struct ProviderWorkspaceMutationResult;
struct ReadScreenResult;
struct ReadScrollbackResult;
struct ReattachViewResult;
struct ReleaseWorkspaceNamesResult;
struct RemoteHostAppPermissions;
struct RemoteHostAppResult;
struct RenderCursor;
enum class RenderGraphicFormat;
struct RenderGraphicImage;
struct RenderGraphicPlacement;
struct RenderGraphics;
struct RenderGraphicsDelta;
struct RenderRow;
struct RenderRun;
enum class RenderUnderline;
struct ReportAgentResult;
struct ResizeSurfaceResult;
struct ResolveTerminalResult;
struct ResourceSelectors;
struct RowHeight;
struct RowMarkerPoint;
struct RunResult;
struct SavedTabGroupMember;
struct SavedTabGroupRecord;
struct Screen;
struct ScreenGroupRun;
struct SelectionPane;
struct SelectionScreen;
struct SendExpectAgent;
struct ServerStatsCommandConnections;
struct ServerStatsCommandRow;
struct ServerStatsCommands;
struct ServerStatsConnections;
struct ServerStatsDisk;
struct ServerStatsDiskCheckpoints;
struct ServerStatsDiskFile;
struct ServerStatsDiskJournal;
struct ServerStatsDiskJournalKind;
struct ServerStatsDiskSegmentCodec;
struct ServerStatsDiskSegmentKind;
struct ServerStatsDiskSegments;
struct ServerStatsHistogram;
struct ServerStatsHookQueue;
struct ServerStatsJournalFollower;
struct ServerStatsJournalFollowers;
struct ServerStatsJournalWriter;
struct ServerStatsLockDetail;
struct ServerStatsLockHolder;
struct ServerStatsLockSite;
struct ServerStatsLockSiteDetail;
struct ServerStatsLockStall;
struct ServerStatsLocks;
struct ServerStatsRegistryLock;
struct ServerStatsResourceProjection;
struct ServerStatsResult;
struct ServerStatsWritePath;
enum class ServerStatsWriterPhase;
struct SetCellPixelsResult;
struct SetClientInfoResult;
struct SetHostSizePolicyResult;
struct SetSizeCountsResult;
struct SetSizePolicyResult;
struct SetTerminalIdlePolicyResult;
struct SetTerminalKeepResult;
struct SetTerminalTailPinResult;
struct ShownProgramStatus;
struct ShutdownDaemonResult;
struct SidebarPluginResult;
struct Size;
struct SizeDetachActor;
enum class SizeDeviceKind;
enum class SizeMode;
struct SizeParticipant;
struct SizePolicy;
enum class SizeReason;
struct SizeState;
struct SizingIdentity;
struct SnapshotRequestHave;
struct SnapshotRequestResult;
enum class SplitDirection;
struct SplitRespawn;
enum class SplitSizingPolicy;
struct SurfaceResult;
struct Tab;
struct TabAttention;
struct TabGroupEndedTerminal;
struct TabGroupOutcome;
struct TabGroupRecord;
struct TabGroupRun;
struct TabPlace;
struct TabRef;
struct TerminalClipboardHost;
enum class TerminalClipboardHostKind;
enum class TerminalClipboardLocation;
struct TerminalClipboardReplyResult;
struct TerminalClipboardSubscribeResult;
struct TerminalColorOverrides;
struct TerminalColors;
struct TerminalCommandContext;
enum class TerminalCommandContextIntent;
struct TerminalCommandContextResult;
struct TerminalCommandDeleteResult;
struct TerminalCommandHistoryResult;
struct TerminalCommandList;
struct TerminalCommandRecord;
struct TerminalEventsResult;
struct TerminalExit;
struct TerminalExitOutcome;
struct TerminalHistoryPage;
struct TerminalHistoryPagesResult;
enum class TerminalKey;
enum class TerminalKeyAction;
struct TerminalKeyInput;
struct TerminalLastCommand;
struct TerminalLastCommandResult;
enum class TerminalLifecycle;
struct TerminalModifiers;
struct TerminalPlacement;
struct TerminalPortsListener;
struct TerminalPortsResult;
struct TerminalReadRangeResult;
struct TerminalRecord;
struct TerminalRegistryEvent;
struct TerminalResourceHost;
struct TerminalResourceProcess;
struct TerminalResources;
struct TerminalResourcesResult;
struct TerminalResumeCommandResult;
struct Tree;
enum class ViewAttachmentOutcome;
struct ViewportPaneWidthResult;
struct ViewportSplitWidth;
struct VtStateResult;
struct WaitForResult;
struct Workspace;
struct WorkspaceFirstTab;
struct WorkspaceGroup;
struct WorkspaceMutationResult;
struct ZoomPaneResult;
struct AckTabNotificationsRequest;
struct AddScreensToScreenGroupRequest;
struct AddTabsToTabGroupRequest;
struct ApiDescribeRequest;
struct ApiListRequest;
struct ApiLlmsRequest;
struct ApplyLayoutRequest;
struct AttachSurfaceRequest;
struct BindConversationTabSessionRequest;
struct BindConversationTabSessionResult;
struct BrowserActivateRequest;
struct BrowserBackRequest;
struct BrowserForwardRequest;
struct BrowserFramePresentedRequest;
struct BrowserHostProviderRequest;
struct BrowserInsertTextRequest;
struct BrowserKeyRequest;
struct BrowserKeyPressRequest;
struct BrowserMouseRequest;
struct BrowserMouseGuardedRequest;
struct BrowserNavigateRequest;
struct BrowserReloadRequest;
struct BrowserWheelRequest;
struct BrowserWheelGuardedRequest;
struct CancelCreatingInputRequest;
struct CancelCreatingInputResult;
struct ChiefInspectRequest;
struct ChiefInspectResult;
struct ChiefWorkRequest;
struct ChiefWorkResult;
struct ClearHistoryRequest;
struct ClearWindowTitleRequest;
struct ClientFocusRequest;
struct ClientFocusResult;
struct ClosePaneRequest;
struct CloseProviderManagedWorkspaceRequest;
struct CloseScreenRequest;
struct CloseScreenGroupRequest;
struct CloseSurfaceRequest;
struct CloseTabGroupRequest;
struct CloseTabGroupResult;
struct CloseTabsRequest;
struct CloseTerminalRequest;
struct CloseWorkspaceRequest;
struct CloudAttachmentLinkRequest;
struct CloudAttachmentLinkResult;
struct CloudAttachmentReadRequest;
struct CloudAttachmentReadResult;
struct CloudAttachmentUploadRequest;
struct CloudAttachmentUploadResult;
struct CloudConversationHistoryRequest;
struct CloudConversationLiveRequest;
struct CloudConversationOpRequest;
struct CloudConversationPresenceRequest;
struct CloudConversationRunRequest;
struct CloudConversationRunsRequest;
struct CloudConversationSnapshotRequest;
struct CloudConversationSubscribeRequest;
struct CloudConversationThreadRequest;
struct CloudConversationTypingRequest;
struct CloudConversationUnsubscribeRequest;
struct CloudEnvironmentRequest;
struct CloudHostReplicaClearRequest;
struct CloudHostReplicaSetRequest;
struct CloudHostReplicaStatusRequest;
struct CloudInboxListRequest;
struct CloudInboxOpRequest;
struct CloudInboxSubscribeRequest;
struct CloudInboxUnsubscribeRequest;
struct CloudMuxAckRequest;
struct CloudMuxSubscribeRequest;
struct CloudMuxUnsubscribeRequest;
struct CloudParticipantAvatarGetRequest;
struct CloudRequestsListRequest;
struct CloudSelfhostInfoRequest;
struct CloudSessionClearRequest;
struct CloudSessionSetRequest;
struct CloudSessionStatusRequest;
struct ComputerUseApprovalsRequest;
struct ComputerUseConfigRequest;
struct ComputerUseEndpointRequest;
struct ConversationAgentTokenRequest;
struct ConversationAgentTokenResult;
struct ConversationAttachmentLinkRequest;
struct ConversationAttachmentLinkResult;
struct ConversationAttachmentReadRequest;
struct ConversationAttachmentReadResult;
struct ConversationAttachmentUploadRequest;
struct ConversationAttachmentUploadResult;
struct ConversationBindRequest;
struct ConversationBindResult;
struct ConversationCreateRequest;
struct ConversationCreateResult;
struct ConversationDraftRequest;
struct ConversationDraftResult;
struct ConversationHistoryRequest;
struct ConversationHistoryResult;
struct ConversationImportRequest;
struct ConversationImportResult;
struct ConversationInboxOpRequest;
struct ConversationInboxOpResult;
struct ConversationLinkResolveRequest;
struct ConversationLinkResolveResult;
struct ConversationListRequest;
struct ConversationListResult;
struct ConversationLiveRequest;
struct ConversationLiveResult;
struct ConversationLivePublishRequest;
struct ConversationOpRequest;
struct ConversationOpResult;
struct ConversationRunRequest;
struct ConversationRunResult;
struct ConversationRunAppendRequest;
struct ConversationRunAppendResult;
struct ConversationRunsRequest;
struct ConversationRunsResult;
struct ConversationScheduledListRequest;
struct ConversationScheduledListResult;
struct ConversationScheduledOpRequest;
struct ConversationScheduledOpResult;
struct ConversationSearchRequest;
struct ConversationSearchResult;
struct ConversationSnapshotRequest;
struct ConversationSnapshotResult;
struct ConversationThreadRequest;
struct ConversationThreadResult;
struct ConversationTypingRequest;
struct CopyRequest;
struct CreateBookmarkRequest;
struct CreateBrowserProfileRequest;
struct CreatePersonalGroupRequest;
struct CreateProfileRequest;
struct CreateScreenGroupRequest;
struct CreateSurfaceWithReceiptRequest;
struct CreateTabGroupRequest;
struct CreateTerminalRequest;
struct CreateWorkspaceRequest;
struct CreateWorkspaceGroupRequest;
struct DeleteBookmarkRequest;
struct DeleteBookmarkResult;
struct DeleteBrowserProfileRequest;
struct DeletePersonalGroupRequest;
struct DeleteProfileRequest;
struct DeleteSavedScreenGroupRequest;
struct DeleteSavedTabGroupRequest;
struct DeleteSavedTabGroupResult;
struct DeleteTerminalCommandsRequest;
struct DeleteWorkspaceGroupRequest;
struct DescribeApiRequest;
struct DetachAttachedViewRequest;
struct DetachClientRequest;
struct DeviceSetupRequest;
struct ExportLayoutRequest;
struct FeedLocalHandoffAbortRequest;
struct FeedLocalHandoffBeginRequest;
struct FeedLocalHandoffDoneRequest;
struct FeedLocalListRequest;
struct FeedLocalReadRequest;
struct FloatPaneRequest;
struct FlushLaunchSnapshotRequest;
struct FlushLaunchSnapshotResult;
struct FocusDirectionRequest;
struct FocusPaneRequest;
struct ForgetSessionRequest;
struct GetBlobRequest;
struct GetBrowserProviderRequest;
struct GetCellPixelsRequest;
struct GetFrontendBrowserHistoryRequest;
struct GetFrontendProjectionRequest;
struct GetHostSizePolicyRequest;
struct GetSizeStateRequest;
struct HistorySearchRequest;
struct HistorySearchResult;
struct HomeInboxRequest;
struct HomeInboxResult;
struct IdentifyRequest;
struct IdsRequest;
struct ImportBookmarksRequest;
struct ImportBookmarksResult;
struct ImportSessionOrganizationRequest;
struct JournalFrontendEventRequest;
struct JournalFrontendEventResult;
struct ListAgentsRequest;
struct ListBookmarksRequest;
struct ListBookmarksResult;
struct ListClientsRequest;
struct ListClientsResult;
struct ListNotificationsRequest;
struct ListPersonalRequest;
struct ListSavedScreenGroupsRequest;
struct ListSavedTabGroupsRequest;
struct ListSavedTabGroupsResult;
struct ListTabGroupsRequest;
struct ListTabGroupsResult;
struct ListTerminalCommandsRequest;
struct ListTerminalsRequest;
struct ListWorkspaceGroupsRequest;
struct ListWorkspacesRequest;
struct LiveAutoRequest;
struct MachineListeningTcpRequest;
struct MachineUsageRequest;
struct MarkWorkspacesProviderManagedRequest;
struct MintTerminalRendererRequest;
struct MintTerminalRendererByTerminalRequest;
struct MoveBookmarkRequest;
struct MoveBrowserProfileRequest;
struct MoveColumnRequest;
struct MovePersonalGroupRequest;
struct MoveProfileRequest;
struct MoveScreenRequest;
struct MoveScreenGroupRequest;
struct MoveTabRequest;
struct MoveTabGroupRequest;
struct MoveTabGroupToColumnRequest;
struct MoveTabGroupToNewWorkspaceRequest;
struct MoveTabGroupToSplitRequest;
struct MoveTabToColumnRequest;
struct MoveTabToNewWorkspaceRequest;
struct MoveTabToSplitRequest;
struct MoveTabToWorkspaceRequest;
struct MoveTerminalRequest;
struct MoveWorkspaceRequest;
struct MoveWorkspaceGroupRequest;
struct MoveWorkspaceToGroupRequest;
struct NewBrowserTabRequest;
struct NewConversationTabRequest;
struct NewConversationTabResult;
struct NewFrontendBrowserTabRequest;
struct NewPaneRequest;
struct NewPaneRightRequest;
struct NewRemoteTerminalTabRequest;
struct NewRowRequest;
struct NewScreenRequest;
struct NewTabRequest;
struct NewWorkspaceRequest;
struct NoteSizeActivityRequest;
struct NotifyRequest;
struct OfferLinkToPhoneRequest;
struct PageCredentialRequest;
struct PairingResponseRequest;
struct PaneNeighborRequest;
struct ParkTabsRequest;
struct PasteImageRequest;
struct PasteImageResult;
struct PinWorkspaceRequest;
struct PingRequest;
struct ProcessCensusRequest;
struct ProcessInfoRequest;
struct ProgramResumeRecordsRequest;
struct PutBlobRequest;
struct PutFrontendProjectionRequest;
struct PutSessionRequest;
struct QuickTerminalRequest;
struct ReadScreenRequest;
struct ReadScrollbackRequest;
struct ReattachViewRequest;
struct RecordNotificationDeliveryRequest;
struct RegisterBrowserProviderRequest;
struct ReleaseAttachedViewSizeRequest;
struct ReleaseSurfaceSizeRequest;
struct ReleaseWorkspaceNamesRequest;
struct ReloadConfigRequest;
struct ReloadConfigResult;
struct RemoteHostAppRequest;
struct RemoteHostCallRequest;
struct RemoteHostConfigRequest;
struct RemoteHostStatusRequest;
struct RemoteTerminalSnapshotRequest;
struct RemoveScreensFromScreenGroupRequest;
struct RemoveTabsFromTabGroupRequest;
struct RemoveTabsFromTabGroupResult;
struct RenamePaneRequest;
struct RenameProviderManagedWorkspaceRequest;
struct RenameScreenRequest;
struct RenameSurfaceRequest;
struct RenameWorkspaceRequest;
struct ReopenSavedScreenGroupRequest;
struct ReopenSavedTabGroupRequest;
struct ReportAgentRequest;
struct ReportFocusRequest;
struct ResizeAttachedViewRequest;
struct ResizeSurfaceRequest;
struct ResolveTerminalRequest;
struct RestartTabRequest;
struct RunRequest;
struct SaveScreenGroupRequest;
struct SaveTabGroupRequest;
struct SaveTabGroupResult;
struct ScrollSurfaceRequest;
struct SelectScreenRequest;
struct SelectTabRequest;
struct SelectWorkspaceRequest;
struct SendRequest;
struct SendResult;
struct SendKeyRequest;
struct ServerStatsRequest;
struct SetAttachVisibilityRequest;
struct SetAttachVisibilityResult;
struct SetCellPixelsRequest;
struct SetClientInfoRequest;
struct SetClientSizingRequest;
struct SetColumnDockRequest;
struct SetDefaultColorsRequest;
struct SetDividerVisibleRequest;
struct SetFrontendBrowserHistoryRequest;
struct SetHostSizePolicyRequest;
struct SetLayoutSizesRequest;
struct SetPersonalTerminalRequest;
struct SetPersonalWorkspaceRequest;
struct SetProfileFollowsRequest;
struct SetRatioRequest;
struct SetRowHeightsRequest;
struct SetScreenMetadataRequest;
struct SetScreenPinnedRequest;
struct SetSessionIconRequest;
struct SetSizeCountsRequest;
struct SetSizePolicyRequest;
struct SetSplitRatioRequest;
struct SetTabPinnedRequest;
struct SetTerminalCommandHistoryRequest;
struct SetTerminalIdlePolicyRequest;
struct SetTerminalKeepRequest;
struct SetTerminalTailPinRequest;
struct SetViewportPaneWidthRequest;
struct SetWindowTitleRequest;
struct SetWorkspaceLabelRequest;
struct SetWorkspaceMetadataRequest;
struct ShellReadRequest;
struct ShellRunRequest;
struct ShellStopRequest;
struct ShutdownDaemonRequest;
struct SidebarPluginRequest;
struct SnapshotRequestRequest;
struct SplitRequest;
struct SubscribeRequest;
struct SubscribeActivityRequest;
struct SwapPaneRequest;
struct TerminalClipboardReplyRequest;
struct TerminalClipboardSubscribeRequest;
struct TerminalCommandContextRequest;
struct TerminalEventsRequest;
struct TerminalFindRequest;
struct TerminalHistoryRequest;
struct TerminalLastCommandRequest;
struct TerminalPortsRequest;
struct TerminalReadRangeRequest;
struct TerminalResourcesRequest;
struct TerminalResumeCommandRequest;
struct UndoLayoutRequest;
struct UngroupScreenGroupRequest;
struct UngroupTabGroupRequest;
struct UngroupTabGroupResult;
struct UnpinWorkspaceRequest;
struct UnregisterBrowserProviderRequest;
struct UnsaveScreenGroupRequest;
struct UnsaveTabGroupRequest;
struct UnsaveTabGroupResult;
struct UpdateBookmarkRequest;
struct UpdateBrowserProfileRequest;
struct UpdateFrontendBrowserTabRequest;
struct UpdatePersonalGroupRequest;
struct UpdateProfileRequest;
struct UpdateRemoteTerminalTabRequest;
struct UpdateScreenGroupRequest;
struct UpdateTabGroupRequest;
struct UpdateWorkspaceGroupRequest;
struct UrlOpenRequest;
struct UrlOpenClaimRequest;
struct UrlOpenResultRequest;
struct UrlOpenSubscribeRequest;
struct VaultEnvRequest;
struct VtStateRequest;
struct WaitForRequest;
struct WsListenRequest;
struct ZoomPaneRequest;
struct ActivityChangedEvent;
struct AgentChangedEvent;
struct AgentCliFrameEvent;
struct AgentCliLeanEvent;
struct AgentInventoryChangedEvent;
struct AgentInventoryWatchEndedEvent;
struct AgentPresenceChangedEvent;
struct AgentSessionShareChangedEvent;
struct AppsCloudMachineEvent;
struct BellEvent;
struct BookmarksChangedEvent;
struct BrowserStateEvent;
struct ChiefChangedEvent;
struct ClientAttachedEvent;
struct ClientChangedEvent;
struct ClientDetachedEvent;
struct ClientDisconnectedByEvent;
struct ClientListInvalidatedEvent;
struct CloudConversationChangedEvent;
struct CloudConversationLiveEvent;
struct CloudConversationPresenceEvent;
struct CloudConversationResyncedEvent;
struct CloudConversationRunChangedEvent;
struct CloudConversationTypingEvent;
struct CloudHostReplicaNeededEvent;
struct CloudInboxChangedEvent;
struct CloudInboxResetEvent;
struct CloudMuxResyncedEvent;
struct CloudMuxWakeEvent;
struct CloudSessionNeededEvent;
struct CloudSubscriptionStateEvent;
struct ColorsChangedEvent;
struct ConfigReloadRequestedEvent;
struct ConversationChangedEvent;
struct ConversationDraftEvent;
struct ConversationInboxChangedEvent;
struct ConversationLiveEvent;
struct ConversationRunChangedEvent;
struct ConversationScheduledChangedEvent;
struct ConversationTypingEvent;
struct DaemonShutdownEvent;
struct DetachedEvent;
struct DeviceSetupStepEvent;
struct EmptyEvent;
struct FeedReportsChangedEvent;
struct FeedViewChangedEvent;
struct FrameEvent;
struct FrontendProjectionChangedEvent;
struct GraphicsStatusEvent;
struct HistoryChangedEvent;
struct KeybindingsChangedEvent;
struct LayoutChangedEvent;
struct MachineUsageChangedEvent;
struct NotificationEvent;
struct OutputEvent;
struct OverflowEvent;
struct PairingRequestedEvent;
struct PairingResolvedEvent;
struct PaneAddedEvent;
struct PaneClosedEvent;
struct ParticipantAvatarChangedEvent;
struct PersonalChangedEvent;
struct PhoneOpenLinkEvent;
struct ProgramStatusChangedEvent;
struct RenderDeltaEvent;
struct RenderStateEvent;
struct ResizedEvent;
struct ScreenAddedEvent;
struct ScreenChangedEvent;
struct ScreenClosedEvent;
struct ScreenDeviceChangedEvent;
struct ScreenRenamedEvent;
struct ScrollChangedEvent;
struct SelectionChangedEvent;
struct SettingsChangedEvent;
struct SidebarDocChangedEvent;
struct SizeStateEvent;
struct StashChangedEvent;
struct StatusEvent;
struct SurfaceExitedEvent;
struct SurfaceOutputEvent;
struct SurfaceResizeFailedEvent;
struct SurfaceResizedEvent;
struct TabAddedEvent;
struct TabChangedEvent;
struct TabClosedEvent;
struct TabRenamedEvent;
struct TerminalClipboardReadEvent;
struct TerminalClipboardReadCancelledEvent;
struct TerminalInputUnclaimedEvent;
struct TerminalReapedEvent;
struct TerminalRegistryChangedEvent;
struct TitleChangedEvent;
struct TreeChangedEvent;
struct UrlOpenEvent;
struct VtStateEvent;
struct WindowTitleRequestedEvent;
struct WorkspaceAddedEvent;
struct WorkspaceChangedEvent;
struct WorkspaceClosedEvent;
struct WorkspaceMovedEvent;
struct WorkspacePresentationChangedEvent;
struct WorkspaceRenamedEvent;
enum class ChiefWorkAgentState;
enum class ChiefWorkTaskStatus;
enum class CopyResultMode;
struct DeclarativeLayoutLeaf;
struct DeclarativeLayoutSplit;
struct DeclarativeLayoutStack;
struct FrontendJournalEventFocus;
struct FrontendJournalEventResize;
struct FrontendJournalEventViewport;
enum class IdMappingKind;
struct LayoutLeaf;
struct LayoutSplit;
struct LayoutStack;
enum class SnapshotRequestResultStatus;
enum class TabBrowserRenderer;
enum class TabBrowserSource;
enum class TabBrowserStatus;
enum class TabKind;
struct TerminalExitOutcomeExit;
struct TerminalExitOutcomeSignal;
struct TerminalExitOutcomeUnknown;
enum class WorkspaceKind;
struct WorkspaceFirstTabBrowser;
enum class AttachSurfaceRequestMode;
enum class BrowserKeyRequestKind;
enum class BrowserMouseRequestKind;
enum class BrowserMouseGuardedRequestKind;
struct CloudAttachmentUploadResultStored;
struct ConversationAttachmentUploadResultStored;
enum class CopyRequestMode;
enum class CreateWorkspaceRequestKind;
enum class IdsRequestKind;
enum class SubscribeRequestTreeEvents;
enum class ZoomPaneRequestMode;
enum class AppsCloudMachineEventKind;
enum class BrowserStateEventStatus;
enum class ChiefChangedEventChange;
enum class ClientAttachedEventTransport;
enum class GraphicsStatusEventKind;
enum class KeybindingsChangedEventOrigin;
enum class SettingsChangedEventOrigin;
struct CloudAttachmentUploadResultStoredPoster;
struct CloudAttachmentUploadResultStoredPreview;
struct ConversationAttachmentUploadResultStoredPoster;
struct ConversationAttachmentUploadResultStoredPreview;

struct Id {
    std::uint64_t value{};
    friend bool operator==(const Id&, const Id&) = default;
};

struct AckTabNotificationsRequest {
    Id surface{};
    friend bool operator==(const AckTabNotificationsRequest&, const AckTabNotificationsRequest&) = default;
};

struct ActivitySnapshot {
    std::uint32_t attached_clients{};
    Field<std::uint64_t> echo_at_ms{};
    Field<std::uint64_t> echo_input_at_ms{};
    std::optional<std::uint64_t> last_agent_action_at_ms{};
    Field<std::uint64_t> last_person_attach_at_ms{};
    std::optional<std::uint64_t> last_user_input_at_ms{};
    std::uint32_t live_agents{};
    friend bool operator==(const ActivitySnapshot&, const ActivitySnapshot&) = default;
};

struct ActivityChangedEvent {
    ActivitySnapshot activity{};
    friend bool operator==(const ActivityChangedEvent&, const ActivityChangedEvent&) = default;
};

struct ActivitySubscribeResult {
    ActivitySnapshot activity{};
    friend bool operator==(const ActivitySubscribeResult&, const ActivitySubscribeResult&) = default;
};

struct AddScreensToScreenGroupRequest {
    std::string group{};
    Field<std::uint64_t> index{};
    std::vector<Id> screens{};
    friend bool operator==(const AddScreensToScreenGroupRequest&, const AddScreensToScreenGroupRequest&) = default;
};

struct TabRef {
    Json value{};
    friend bool operator==(const TabRef&, const TabRef&) = default;
};

struct AddTabsToTabGroupRequest {
    std::string group{};
    std::vector<TabRef> surfaces{};
    Field<std::string> transaction{};
    friend bool operator==(const AddTabsToTabGroupRequest&, const AddTabsToTabGroupRequest&) = default;
};

enum class AgentSource {
    plugin,
    detected,
    socket,
    hook,
};

enum class AgentState {
    working,
    blocked,
    idle,
    done,
    unknown,
};

struct AgentChangedEvent {
    Field<std::string> agent{};
    Field<std::string> agent_session_id{};
    Field<std::string> last_prompt{};
    std::optional<std::string> session{};
    std::optional<std::uint64_t> since_ms{};
    AgentSource source{};
    AgentState state{};
    Id surface{};
    std::optional<std::string> terminal_id{};
    std::uint64_t updated_at_ms{};
    friend bool operator==(const AgentChangedEvent&, const AgentChangedEvent&) = default;
};

struct Base64 {
    std::string value{};
    friend bool operator==(const Base64&, const Base64&) = default;
};

struct AgentCliFrameEvent {
    std::optional<std::uint64_t> base{};
    std::uint16_t cols{};
    bool cursor_visible{};
    std::uint16_t cursor_x{};
    std::uint16_t cursor_y{};
    Base64 data{};
    std::uint64_t frame{};
    std::uint16_t rows{};
    std::string stream{};
    Id surface{};
    friend bool operator==(const AgentCliFrameEvent&, const AgentCliFrameEvent&) = default;
};

struct AgentCliLeanEvent {
    Base64 f{};
    Id surface{};
    friend bool operator==(const AgentCliLeanEvent&, const AgentCliLeanEvent&) = default;
};

struct AgentInventoryChangedEvent {
    std::string machine{};
    std::uint64_t revision{};
    std::string watch_id{};
    friend bool operator==(const AgentInventoryChangedEvent&, const AgentInventoryChangedEvent&) = default;
};

struct AgentInventoryWatchEndedEvent {
    std::string machine{};
    std::string reason{};
    std::string watch_id{};
    friend bool operator==(const AgentInventoryWatchEndedEvent&, const AgentInventoryWatchEndedEvent&) = default;
};

enum class AgentPresenceActivity {
    thinking,
    editing,
    reading,
    running,
    browsing,
    computer_use,
    waiting,
};

struct AgentPresenceChangedEvent {
    std::optional<AgentPresenceActivity> activity{};
    std::optional<std::string> agent{};
    std::optional<std::uint64_t> line{};
    std::optional<std::string> path{};
    std::optional<std::string> session{};
    Id surface{};
    std::optional<std::string> tool{};
    std::optional<std::uint64_t> updated_at_ms{};
    friend bool operator==(const AgentPresenceChangedEvent&, const AgentPresenceChangedEvent&) = default;
};

struct AgentRecord {
    Field<std::string> agent{};
    Field<std::string> agent_session_id{};
    Field<std::string> last_prompt{};
    std::optional<std::string> session{};
    std::optional<std::uint64_t> since_ms{};
    AgentSource source{};
    AgentState state{};
    Field<AgentState> status{};
    Id surface{};
    std::optional<std::string> terminal_id{};
    std::uint64_t updated_at_ms{};
    friend bool operator==(const AgentRecord&, const AgentRecord&) = default;
};

enum class AgentReportSource {
    socket,
    hook,
};

struct AgentSessionShareChangedEvent {
    std::string session{};
    friend bool operator==(const AgentSessionShareChangedEvent&, const AgentSessionShareChangedEvent&) = default;
};

struct AgentSessionSource {
    Field<std::string> harness{};
    std::string host{};
    Field<std::string> host_name{};
    Field<std::string> session{};
    friend bool operator==(const AgentSessionSource&, const AgentSessionSource&) = default;
};

struct ApiDescribeRequest {
    std::string method{};
    friend bool operator==(const ApiDescribeRequest&, const ApiDescribeRequest&) = default;
};

struct ApiListRequest {
    friend bool operator==(const ApiListRequest&, const ApiListRequest&) = default;
};

struct ApiLlmsRequest {
    friend bool operator==(const ApiLlmsRequest&, const ApiLlmsRequest&) = default;
};

struct AppliedPane {
    Id pane{};
    Id surface{};
    friend bool operator==(const AppliedPane&, const AppliedPane&) = default;
};

struct DeclarativeLayoutLeaf {
    Field<std::vector<std::string>> command{};
    Field<std::string> cwd{};
    friend bool operator==(const DeclarativeLayoutLeaf&, const DeclarativeLayoutLeaf&) = default;
};

enum class SplitDirection {
    right,
    down,
};

struct DeclarativeLayoutStack {
    Id expanded{};
    std::vector<Id> panes{};
    friend bool operator==(const DeclarativeLayoutStack&, const DeclarativeLayoutStack&) = default;
};

struct DeclarativeLayoutSplit {
    std::shared_ptr<DeclarativeLayout> a{};
    std::shared_ptr<DeclarativeLayout> b{};
    SplitDirection dir{};
    float ratio{};
    friend bool operator==(const DeclarativeLayoutSplit&, const DeclarativeLayoutSplit&) = default;
};

struct DeclarativeLayout {
    using Variant = std::variant<DeclarativeLayoutLeaf, DeclarativeLayoutSplit, DeclarativeLayoutStack>;
    Variant value{};
    friend bool operator==(const DeclarativeLayout&, const DeclarativeLayout&) = default;
};

struct ApplyLayoutRequest {
    Field<std::uint16_t> cols{};
    DeclarativeLayout layout{};
    Field<std::string> name{};
    Field<std::uint16_t> rows{};
    Field<Id> workspace{};
    friend bool operator==(const ApplyLayoutRequest&, const ApplyLayoutRequest&) = default;
};

struct ApplyLayoutResult {
    std::vector<AppliedPane> panes{};
    Id screen{};
    friend bool operator==(const ApplyLayoutResult&, const ApplyLayoutResult&) = default;
};

enum class AppsCloudMachineEventKind {
    record,
    live,
    lost,
};

struct JsonValue {
    Json value{};
    friend bool operator==(const JsonValue&, const JsonValue&) = default;
};

struct AppsCloudMachineEvent {
    AppsCloudMachineEventKind kind{};
    std::string machine{};
    std::optional<JsonValue> record{};
    friend bool operator==(const AppsCloudMachineEvent&, const AppsCloudMachineEvent&) = default;
};

enum class AttachSurfaceRequestMode {
    bytes,
    render,
};

struct AttachSurfaceRequest {
    Field<std::uint16_t> cols{};
    Field<std::string> expected_generation{};
    Field<std::string> expected_terminal_id{};
    Field<std::uint64_t> hybrid_frame{};
    Field<std::string> hybrid_stream{};
    Field<AttachSurfaceRequestMode> mode{};
    Field<std::uint32_t> output_coalesce_ms{};
    Field<std::uint32_t> replay_history_rows{};
    Field<std::uint64_t> replay_history_start{};
    Field<std::string> resume_generation{};
    Field<std::uint64_t> resume_max_bytes{};
    Field<std::uint64_t> resume_offset{};
    Field<std::uint16_t> rows{};
    Field<std::string> snapshot{};
    std::optional<bool> snapshot_images{};
    std::optional<bool> snapshot_local_history{};
    Field<std::uint16_t> snapshot_version{};
    Field<Id> surface{};
    Field<std::uint64_t> viewer_backlog_bytes{};
    friend bool operator==(const AttachSurfaceRequest&, const AttachSurfaceRequest&) = default;
};

enum class ViewAttachmentOutcome {
    applied,
    passive,
    superseded,
};

struct AttachedViewOutcomeResult {
    ViewAttachmentOutcome outcome{};
    friend bool operator==(const AttachedViewOutcomeResult&, const AttachedViewOutcomeResult&) = default;
};

struct AttachedViewResizeResult {
    bool accepted{};
    ViewAttachmentOutcome outcome{};
    std::optional<std::string> participant{};
    std::optional<std::uint64_t> reservation_id{};
    friend bool operator==(const AttachedViewResizeResult&, const AttachedViewResizeResult&) = default;
};

struct BellEvent {
    Id surface{};
    friend bool operator==(const BellEvent&, const BellEvent&) = default;
};

struct BindConversationTabSessionRequest {
    std::optional<std::string> expected_session{};
    Field<std::string> harness{};
    std::string session{};
    Id surface{};
    friend bool operator==(const BindConversationTabSessionRequest&, const BindConversationTabSessionRequest&) = default;
};

struct ConversationTabRecord {
    std::optional<AgentSessionSource> agent_session{};
    std::optional<std::string> conversation{};
    std::optional<std::string> owner{};
    std::optional<std::string> page{};
    std::optional<std::string> route{};
    friend bool operator==(const ConversationTabRecord&, const ConversationTabRecord&) = default;
};

struct BindConversationTabSessionResult {
    ConversationTabRecord conversation{};
    bool replayed{};
    Id surface{};
    friend bool operator==(const BindConversationTabSessionResult&, const BindConversationTabSessionResult&) = default;
};

struct Bookmark {
    std::string browser_profile_id{};
    std::uint64_t created_ms{};
    std::optional<std::string> favicon_key{};
    std::optional<std::string> icon{};
    std::string id{};
    std::uint64_t index{};
    std::string kind{};
    std::optional<std::uint64_t> last_used_ms{};
    std::string parent{};
    std::optional<std::string> source_key{};
    std::string title{};
    std::optional<std::string> url{};
    Json::Object additional_properties{};
    friend bool operator==(const Bookmark&, const Bookmark&) = default;
};

struct BookmarkChangeResult {
    Bookmark bookmark{};
    bool changed{};
    bool replayed{};
    Json::Object additional_properties{};
    friend bool operator==(const BookmarkChangeResult&, const BookmarkChangeResult&) = default;
};

struct BookmarkImportNode {
    std::optional<std::vector<std::shared_ptr<BookmarkImportNode>>> children{};
    std::optional<std::uint64_t> created_ms{};
    std::string kind{};
    std::string title{};
    std::optional<std::string> url{};
    friend bool operator==(const BookmarkImportNode&, const BookmarkImportNode&) = default;
};

struct BookmarksChangedEvent {
    std::uint64_t bookmarks_revision{};
    std::string browser_profile_id{};
    friend bool operator==(const BookmarksChangedEvent&, const BookmarksChangedEvent&) = default;
};

struct BrowserActivateRequest {
    Id surface{};
    friend bool operator==(const BrowserActivateRequest&, const BrowserActivateRequest&) = default;
};

struct BrowserBackRequest {
    Id surface{};
    friend bool operator==(const BrowserBackRequest&, const BrowserBackRequest&) = default;
};

struct BrowserForwardRequest {
    Id surface{};
    friend bool operator==(const BrowserForwardRequest&, const BrowserForwardRequest&) = default;
};

struct BrowserFrame {
    Base64 data{};
    std::uint32_t height{};
    std::uint64_t seq{};
    std::uint32_t width{};
    friend bool operator==(const BrowserFrame&, const BrowserFrame&) = default;
};

struct BrowserFramePresentedRequest {
    std::uint64_t frame_seq{};
    Id surface{};
    friend bool operator==(const BrowserFramePresentedRequest&, const BrowserFramePresentedRequest&) = default;
};

struct BrowserHostProviderRequest {
    friend bool operator==(const BrowserHostProviderRequest&, const BrowserHostProviderRequest&) = default;
};

struct BrowserHostProviderResult {
    std::uint32_t host_pid{};
    std::uint32_t listener_pid{};
    std::string secret{};
    std::string socket{};
    friend bool operator==(const BrowserHostProviderResult&, const BrowserHostProviderResult&) = default;
};

struct BrowserInsertTextRequest {
    Id surface{};
    std::string text{};
    friend bool operator==(const BrowserInsertTextRequest&, const BrowserInsertTextRequest&) = default;
};

struct BrowserKeyPressRequest {
    std::string code{};
    std::string key{};
    std::uint32_t modifiers{};
    Id surface{};
    Field<std::string> text{};
    std::uint32_t windows_virtual_key_code{};
    friend bool operator==(const BrowserKeyPressRequest&, const BrowserKeyPressRequest&) = default;
};

enum class BrowserKeyRequestKind {
    down,
    up,
};

struct BrowserKeyRequest {
    std::string code{};
    std::string key{};
    BrowserKeyRequestKind kind{};
    std::uint32_t modifiers{};
    Id surface{};
    Field<std::string> text{};
    std::uint32_t windows_virtual_key_code{};
    friend bool operator==(const BrowserKeyRequest&, const BrowserKeyRequest&) = default;
};

enum class BrowserMouseGuardedRequestKind {
    down,
    up,
    move,
};

struct BrowserMouseGuardedRequest {
    Field<std::string> button{};
    Field<std::uint32_t> click_count{};
    std::uint64_t frame_seq{};
    BrowserMouseGuardedRequestKind kind{};
    Id surface{};
    double x_px{};
    double y_px{};
    friend bool operator==(const BrowserMouseGuardedRequest&, const BrowserMouseGuardedRequest&) = default;
};

enum class BrowserMouseRequestKind {
    down,
    up,
    move,
};

struct BrowserMouseRequest {
    Field<std::string> button{};
    Field<std::uint32_t> click_count{};
    Field<std::uint64_t> frame_seq{};
    BrowserMouseRequestKind kind{};
    Id surface{};
    double x_px{};
    double y_px{};
    friend bool operator==(const BrowserMouseRequest&, const BrowserMouseRequest&) = default;
};

struct BrowserNavigateRequest {
    Id surface{};
    std::string url{};
    friend bool operator==(const BrowserNavigateRequest&, const BrowserNavigateRequest&) = default;
};

enum class BrowserProviderAuthentication {
    none,
    bearer,
};

enum class BrowserProviderHosting {
    daemon,
    native,
};

struct BrowserProviderTarget {
    std::string tab_id{};
    std::string target_id{};
    friend bool operator==(const BrowserProviderTarget&, const BrowserProviderTarget&) = default;
};

struct BrowserProviderSnapshot {
    std::optional<BrowserProviderAuthentication> authentication{};
    bool available{};
    std::optional<std::uint64_t> clients{};
    std::optional<std::string> endpoint{};
    std::optional<BrowserProviderHosting> hosting{};
    std::optional<std::string> provider_id{};
    std::uint64_t revision{};
    std::vector<BrowserProviderTarget> targets{};
    friend bool operator==(const BrowserProviderSnapshot&, const BrowserProviderSnapshot&) = default;
};

struct BrowserProviderUnregisterResult {
    bool removed{};
    friend bool operator==(const BrowserProviderUnregisterResult&, const BrowserProviderUnregisterResult&) = default;
};

struct BrowserReloadRequest {
    Id surface{};
    friend bool operator==(const BrowserReloadRequest&, const BrowserReloadRequest&) = default;
};

enum class BrowserStateEventStatus {
    starting,
    live,
    failed,
};

struct BrowserStateEvent {
    std::uint16_t cols{};
    std::optional<std::string> error{};
    Field<BrowserFrame> frame{};
    bool frames_stalled{};
    std::uint16_t rows{};
    BrowserStateEventStatus status{};
    Id surface{};
    std::string title{};
    std::string url{};
    friend bool operator==(const BrowserStateEvent&, const BrowserStateEvent&) = default;
};

struct BrowserWheelGuardedRequest {
    double delta_y_px{};
    std::uint64_t frame_seq{};
    Id surface{};
    double x_px{};
    double y_px{};
    friend bool operator==(const BrowserWheelGuardedRequest&, const BrowserWheelGuardedRequest&) = default;
};

struct BrowserWheelRequest {
    double delta_y_px{};
    Field<std::uint64_t> frame_seq{};
    Id surface{};
    double x_px{};
    double y_px{};
    friend bool operator==(const BrowserWheelRequest&, const BrowserWheelRequest&) = default;
};

struct CancelCreatingInputRequest {
    std::string terminal_id{};
    friend bool operator==(const CancelCreatingInputRequest&, const CancelCreatingInputRequest&) = default;
};

struct CancelCreatingInputResult {
    bool cancelled{};
    friend bool operator==(const CancelCreatingInputResult&, const CancelCreatingInputResult&) = default;
};

struct CellPixelFailure {
    std::string error{};
    Id surface{};
    friend bool operator==(const CellPixelFailure&, const CellPixelFailure&) = default;
};

struct CellPixelResize {
    std::uint16_t cols{};
    std::uint64_t reservation_id{};
    std::uint16_t rows{};
    Id surface{};
    friend bool operator==(const CellPixelResize&, const CellPixelResize&) = default;
};

struct CellPixelSurface {
    std::uint16_t height_px{};
    Id surface{};
    std::uint16_t width_px{};
    friend bool operator==(const CellPixelSurface&, const CellPixelSurface&) = default;
};

enum class ChiefChangedEventChange {
    created,
    updated,
    deleted,
};

struct ChiefChangedEvent {
    ChiefChangedEventChange change{};
    std::string chief{};
    friend bool operator==(const ChiefChangedEvent&, const ChiefChangedEvent&) = default;
};

struct ChiefInspectRequest {
    std::string path{};
    std::optional<std::map<std::string, std::string, std::less<>>> query{};
    friend bool operator==(const ChiefInspectRequest&, const ChiefInspectRequest&) = default;
};

struct ChiefInspectResult {
    Field<JsonValue> body{};
    Field<std::string> error{};
    std::uint64_t status{};
    friend bool operator==(const ChiefInspectResult&, const ChiefInspectResult&) = default;
};

enum class ChiefWorkAgentState {
    working,
    waiting,
    idle,
    failed,
};

struct ChiefWorkAgent {
    std::string id{};
    std::string name{};
    std::optional<std::uint64_t> started_at{};
    ChiefWorkAgentState state{};
    std::optional<std::string> task{};
    std::optional<std::uint64_t> updated_at{};
    friend bool operator==(const ChiefWorkAgent&, const ChiefWorkAgent&) = default;
};

struct ChiefWorkRequest {
    std::string chief{};
    friend bool operator==(const ChiefWorkRequest&, const ChiefWorkRequest&) = default;
};

enum class ChiefWorkTaskStatus {
    running,
    done,
    failed,
    cancelled,
    unknown,
};

struct ChiefWorkTask {
    std::string command{};
    std::optional<std::string> detail{};
    std::optional<std::uint64_t> ended_at{};
    std::string id{};
    std::string session_id{};
    std::optional<std::uint64_t> started_at{};
    ChiefWorkTaskStatus status{};
    std::string title{};
    friend bool operator==(const ChiefWorkTask&, const ChiefWorkTask&) = default;
};

struct ChiefWorkResult {
    std::vector<ChiefWorkAgent> agents{};
    std::vector<std::string> task_sources{};
    std::vector<ChiefWorkTask> tasks{};
    bool truncated{};
    friend bool operator==(const ChiefWorkResult&, const ChiefWorkResult&) = default;
};

enum class TerminalKey {
    unidentified,
    backquote,
    backslash,
    bracket_left,
    bracket_right,
    comma,
    digit0,
    digit1,
    digit2,
    digit3,
    digit4,
    digit5,
    digit6,
    digit7,
    digit8,
    digit9,
    equal,
    a,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,
    minus,
    period,
    quote,
    semicolon,
    slash,
    backspace,
    enter,
    space,
    tab,
    delete_,
    end,
    home,
    insert,
    page_down,
    page_up,
    arrow_down,
    arrow_left,
    arrow_right,
    arrow_up,
    numpad0,
    numpad1,
    numpad2,
    numpad3,
    numpad4,
    numpad5,
    numpad6,
    numpad7,
    numpad8,
    numpad9,
    numpad_add,
    numpad_backspace,
    numpad_comma,
    numpad_decimal,
    numpad_divide,
    numpad_enter,
    numpad_equal,
    numpad_multiply,
    numpad_subtract,
    numpad_up,
    numpad_down,
    numpad_right,
    numpad_left,
    numpad_begin,
    numpad_home,
    numpad_end,
    numpad_insert,
    numpad_delete,
    numpad_page_up,
    numpad_page_down,
    escape,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    f13,
    f14,
    f15,
    f16,
    f17,
    f18,
    f19,
    f20,
};

enum class TerminalKeyAction {
    press,
    release,
    repeat,
};

struct TerminalModifiers {
    bool alt{};
    bool caps_lock{};
    bool control{};
    bool num_lock{};
    bool shift{};
    bool super{};
    friend bool operator==(const TerminalModifiers&, const TerminalModifiers&) = default;
};

struct TerminalKeyInput {
    Field<TerminalKeyAction> action{};
    Field<std::string> base_layout_codepoint{};
    std::optional<bool> composing{};
    TerminalModifiers consumed_mods{};
    TerminalKey key{};
    bool macos_option_as_alt{};
    TerminalModifiers mods{};
    Field<std::string> shifted_codepoint{};
    Field<std::string> unshifted_codepoint{};
    std::string utf8{};
    friend bool operator==(const TerminalKeyInput&, const TerminalKeyInput&) = default;
};

struct ClearHistoryRequest {
    Field<TerminalKeyInput> fallback_key{};
    Id surface{};
    friend bool operator==(const ClearHistoryRequest&, const ClearHistoryRequest&) = default;
};

struct ClearWindowTitleRequest {
    friend bool operator==(const ClearWindowTitleRequest&, const ClearWindowTitleRequest&) = default;
};

enum class ClientAttachedEventTransport {
    unix_,
    ws,
};

struct ClientAttachedEvent {
    std::uint64_t client{};
    std::optional<std::string> kind{};
    std::optional<std::string> name{};
    ClientAttachedEventTransport transport{};
    friend bool operator==(const ClientAttachedEvent&, const ClientAttachedEvent&) = default;
};

struct ClientChangedEvent {
    std::uint64_t client{};
    std::optional<std::string> kind{};
    std::optional<std::string> name{};
    friend bool operator==(const ClientChangedEvent&, const ClientChangedEvent&) = default;
};

struct ClientDetachedEvent {
    std::uint64_t client{};
    friend bool operator==(const ClientDetachedEvent&, const ClientDetachedEvent&) = default;
};

struct SizeDetachActor {
    Field<std::string> device_name{};
    Field<std::string> display_name{};
    Field<std::string> user_id{};
    friend bool operator==(const SizeDetachActor&, const SizeDetachActor&) = default;
};

struct ClientDisconnectedByEvent {
    std::optional<SizeDetachActor> by{};
    friend bool operator==(const ClientDisconnectedByEvent&, const ClientDisconnectedByEvent&) = default;
};

struct ClientFocusRequest {
    std::string client_id{};
    friend bool operator==(const ClientFocusRequest&, const ClientFocusRequest&) = default;
};

struct ClientFocusResult {
    std::optional<Id> pane{};
    std::optional<std::uint64_t> tab{};
    friend bool operator==(const ClientFocusResult&, const ClientFocusResult&) = default;
};

struct ClientSize {
    std::optional<std::uint16_t> cols{};
    std::optional<std::uint16_t> rows{};
    bool size_participating{};
    Id surface{};
    friend bool operator==(const ClientSize&, const ClientSize&) = default;
};

enum class ClientTransport {
    local,
    unix_,
    ws,
};

struct ClientInfo {
    std::vector<Id> attached{};
    std::optional<std::vector<std::string>> capabilities{};
    std::uint64_t client{};
    std::uint64_t connected_seconds{};
    std::optional<std::string> kind{};
    std::optional<std::string> name{};
    bool self{};
    std::vector<ClientSize> sizes{};
    ClientTransport transport{};
    friend bool operator==(const ClientInfo&, const ClientInfo&) = default;
};

struct ClientListInvalidatedEvent {
    friend bool operator==(const ClientListInvalidatedEvent&, const ClientListInvalidatedEvent&) = default;
};

struct CloseSizingPolicy {
    std::optional<bool> even{};
    std::optional<bool> fit_columns{};
    friend bool operator==(const CloseSizingPolicy&, const CloseSizingPolicy&) = default;
};

struct ClosePaneRequest {
    Field<CloseSizingPolicy> close_sizing{};
    std::optional<bool> end_terminals{};
    Id pane{};
    friend bool operator==(const ClosePaneRequest&, const ClosePaneRequest&) = default;
};

struct CloseProviderManagedWorkspaceRequest {
    std::string authority{};
    std::string key{};
    Id workspace{};
    friend bool operator==(const CloseProviderManagedWorkspaceRequest&, const CloseProviderManagedWorkspaceRequest&) = default;
};

enum class CloseReason {
    session_end,
};

struct CloseScreenGroupRequest {
    std::optional<bool> end_terminals{};
    std::string group{};
    friend bool operator==(const CloseScreenGroupRequest&, const CloseScreenGroupRequest&) = default;
};

struct CloseScreenRequest {
    std::optional<bool> end_terminals{};
    Id screen{};
    friend bool operator==(const CloseScreenRequest&, const CloseScreenRequest&) = default;
};

struct CloseSurfaceRequest {
    Field<CloseSizingPolicy> close_sizing{};
    Id surface{};
    friend bool operator==(const CloseSurfaceRequest&, const CloseSurfaceRequest&) = default;
};

struct CloseTabGroupRequest {
    Field<CloseSizingPolicy> close_sizing{};
    std::optional<bool> end_terminals{};
    std::string group{};
    friend bool operator==(const CloseTabGroupRequest&, const CloseTabGroupRequest&) = default;
};

struct TabGroupEndedTerminal {
    std::string terminal_id{};
    std::optional<std::string> terminal_incarnation{};
    Json::Object additional_properties{};
    friend bool operator==(const TabGroupEndedTerminal&, const TabGroupEndedTerminal&) = default;
};

struct CloseTabGroupResult {
    std::vector<Id> closed{};
    std::string group{};
    std::optional<std::vector<TabGroupEndedTerminal>> terminals{};
    Json::Object additional_properties{};
    friend bool operator==(const CloseTabGroupResult&, const CloseTabGroupResult&) = default;
};

struct CloseTabsRequest {
    Field<CloseSizingPolicy> close_sizing{};
    std::optional<bool> end_terminals{};
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_revision{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    Field<CloseReason> reason{};
    std::vector<TabRef> surfaces{};
    Field<std::string> transaction{};
    friend bool operator==(const CloseTabsRequest&, const CloseTabsRequest&) = default;
};

struct CloseTerminalRequest {
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_revision{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    Field<std::string> tab{};
    Field<std::string> terminal_id{};
    Field<std::string> terminal_incarnation{};
    friend bool operator==(const CloseTerminalRequest&, const CloseTerminalRequest&) = default;
};

struct CloseTerminalResult {
    bool already_closed{};
    std::string generation{};
    std::string registry_id{};
    std::optional<Id> surface{};
    std::string terminal_id{};
    std::optional<std::string> terminal_incarnation{};
    std::uint64_t terminal_revision{};
    friend bool operator==(const CloseTerminalResult&, const CloseTerminalResult&) = default;
};

struct CloseWorkspaceRequest {
    std::optional<bool> end_terminals{};
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_revision{};
    std::optional<bool> if_empty{};
    Field<std::string> key{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    Field<CloseReason> reason{};
    std::optional<bool> report_closed_ids{};
    Field<Id> workspace{};
    friend bool operator==(const CloseWorkspaceRequest&, const CloseWorkspaceRequest&) = default;
};

struct CloudAttachmentLinkRequest {
    std::string conversation{};
    std::string hash{};
    Field<std::string> name{};
    Field<std::string> variant{};
    friend bool operator==(const CloudAttachmentLinkRequest&, const CloudAttachmentLinkRequest&) = default;
};

struct CloudAttachmentLinkResult {
    std::uint64_t expires_in_ms{};
    std::string path{};
    friend bool operator==(const CloudAttachmentLinkResult&, const CloudAttachmentLinkResult&) = default;
};

struct CloudAttachmentReadRequest {
    std::string conversation{};
    std::string hash{};
    Field<std::uint64_t> length{};
    Field<std::uint64_t> offset{};
    Field<std::string> variant{};
    friend bool operator==(const CloudAttachmentReadRequest&, const CloudAttachmentReadRequest&) = default;
};

struct CloudAttachmentReadResult {
    std::uint64_t byte_count{};
    std::string data{};
    bool eof{};
    std::string hash{};
    std::string mime_type{};
    std::uint64_t offset{};
    friend bool operator==(const CloudAttachmentReadResult&, const CloudAttachmentReadResult&) = default;
};

struct CloudAttachmentUploadRequest {
    Field<std::uint64_t> byte_count{};
    Field<std::string> conversation{};
    Field<std::string> data{};
    Field<std::uint64_t> duration_ms{};
    Field<std::uint32_t> height{};
    Field<std::string> mime_type{};
    Field<std::string> name{};
    Field<std::uint64_t> offset{};
    std::string op{};
    Field<std::string> piece{};
    Field<JsonValue> poster{};
    Field<JsonValue> preview{};
    Field<std::string> sha256{};
    Field<std::string> upload{};
    Field<std::uint32_t> width{};
    friend bool operator==(const CloudAttachmentUploadRequest&, const CloudAttachmentUploadRequest&) = default;
};

struct CloudAttachmentUploadResultStoredPoster {
    std::uint64_t byte_count{};
    std::string hash{};
    std::string mime_type{};
    friend bool operator==(const CloudAttachmentUploadResultStoredPoster&, const CloudAttachmentUploadResultStoredPoster&) = default;
};

struct CloudAttachmentUploadResultStoredPreview {
    std::uint64_t byte_count{};
    std::string hash{};
    std::string mime_type{};
    friend bool operator==(const CloudAttachmentUploadResultStoredPreview&, const CloudAttachmentUploadResultStoredPreview&) = default;
};

struct CloudAttachmentUploadResultStored {
    std::uint64_t byte_count{};
    std::string hash{};
    std::string mime_type{};
    Field<CloudAttachmentUploadResultStoredPoster> poster{};
    Field<CloudAttachmentUploadResultStoredPreview> preview{};
    friend bool operator==(const CloudAttachmentUploadResultStored&, const CloudAttachmentUploadResultStored&) = default;
};

struct CloudAttachmentUploadResult {
    Field<std::vector<std::string>> needs{};
    Field<std::uint64_t> received{};
    Field<CloudAttachmentUploadResultStored> stored{};
    Field<std::string> upload{};
    friend bool operator==(const CloudAttachmentUploadResult&, const CloudAttachmentUploadResult&) = default;
};

struct CloudConversationChangedEvent {
    std::optional<std::string> account{};
    std::optional<JsonValue> change{};
    std::string conversation{};
    std::uint64_t rev{};
    std::uint64_t seq{};
    std::string transaction{};
    friend bool operator==(const CloudConversationChangedEvent&, const CloudConversationChangedEvent&) = default;
};

struct CloudConversationHistoryRequest {
    std::uint64_t before_seq{};
    std::string conversation{};
    std::uint32_t limit{};
    friend bool operator==(const CloudConversationHistoryRequest&, const CloudConversationHistoryRequest&) = default;
};

struct CloudConversationLiveEvent {
    std::optional<std::string> account{};
    std::string conversation{};
    std::optional<JsonValue> frame{};
    friend bool operator==(const CloudConversationLiveEvent&, const CloudConversationLiveEvent&) = default;
};

struct CloudConversationLiveRequest {
    std::string conversation{};
    friend bool operator==(const CloudConversationLiveRequest&, const CloudConversationLiveRequest&) = default;
};

struct CloudConversationOpRequest {
    Field<std::string> conversation{};
    std::string idempotency_key{};
    std::optional<JsonValue> op{};
    Field<std::string> origin{};
    friend bool operator==(const CloudConversationOpRequest&, const CloudConversationOpRequest&) = default;
};

struct CloudConversationPresenceParticipant {
    std::string participant{};
    bool viewing{};
    friend bool operator==(const CloudConversationPresenceParticipant&, const CloudConversationPresenceParticipant&) = default;
};

struct CloudConversationPresenceEvent {
    std::optional<std::string> account{};
    std::string conversation{};
    std::vector<CloudConversationPresenceParticipant> participants{};
    friend bool operator==(const CloudConversationPresenceEvent&, const CloudConversationPresenceEvent&) = default;
};

struct CloudConversationPresenceRequest {
    std::string conversation{};
    bool viewing{};
    friend bool operator==(const CloudConversationPresenceRequest&, const CloudConversationPresenceRequest&) = default;
};

struct CloudConversationResyncedEvent {
    std::optional<std::string> account{};
    std::string conversation{};
    std::optional<JsonValue> messages{};
    std::uint64_t rev{};
    std::uint64_t seq{};
    std::optional<JsonValue> summary{};
    friend bool operator==(const CloudConversationResyncedEvent&, const CloudConversationResyncedEvent&) = default;
};

struct CloudConversationRunChangedEvent {
    std::optional<std::string> account{};
    std::string conversation{};
    std::optional<JsonValue> run{};
    std::vector<JsonValue> steps{};
    friend bool operator==(const CloudConversationRunChangedEvent&, const CloudConversationRunChangedEvent&) = default;
};

struct CloudConversationRunRequest {
    Field<std::uint64_t> after_seq{};
    std::string agent{};
    std::string conversation{};
    std::string run{};
    friend bool operator==(const CloudConversationRunRequest&, const CloudConversationRunRequest&) = default;
};

struct CloudConversationRunsRequest {
    std::string agent{};
    Field<std::uint64_t> before_started_at{};
    std::string conversation{};
    Field<std::uint32_t> limit{};
    friend bool operator==(const CloudConversationRunsRequest&, const CloudConversationRunsRequest&) = default;
};

struct CloudConversationSnapshotRequest {
    std::string conversation{};
    std::uint32_t tail{};
    friend bool operator==(const CloudConversationSnapshotRequest&, const CloudConversationSnapshotRequest&) = default;
};

struct CloudConversationSubscribeRequest {
    std::string conversation{};
    friend bool operator==(const CloudConversationSubscribeRequest&, const CloudConversationSubscribeRequest&) = default;
};

struct CloudConversationThreadRequest {
    Field<std::uint64_t> after_seq{};
    std::string conversation{};
    Field<std::uint32_t> limit{};
    std::string root{};
    friend bool operator==(const CloudConversationThreadRequest&, const CloudConversationThreadRequest&) = default;
};

struct CloudConversationTypingEvent {
    std::optional<std::string> account{};
    std::string conversation{};
    bool on{};
    std::string participant{};
    friend bool operator==(const CloudConversationTypingEvent&, const CloudConversationTypingEvent&) = default;
};

struct CloudConversationTypingRequest {
    std::string conversation{};
    bool on{};
    friend bool operator==(const CloudConversationTypingRequest&, const CloudConversationTypingRequest&) = default;
};

struct CloudConversationUnsubscribeRequest {
    std::string conversation{};
    friend bool operator==(const CloudConversationUnsubscribeRequest&, const CloudConversationUnsubscribeRequest&) = default;
};

struct CloudEnvironmentRequest {
    std::string access_token{};
    std::string action{};
    std::optional<JsonValue> params{};
    std::string platform_origin{};
    friend bool operator==(const CloudEnvironmentRequest&, const CloudEnvironmentRequest&) = default;
};

struct CloudHostReplicaClearRequest {
    std::optional<bool> purge{};
    friend bool operator==(const CloudHostReplicaClearRequest&, const CloudHostReplicaClearRequest&) = default;
};

struct CloudHostReplicaNeededEvent {
    Field<std::uint64_t> expires_at{};
    std::string reason{};
    friend bool operator==(const CloudHostReplicaNeededEvent&, const CloudHostReplicaNeededEvent&) = default;
};

struct CloudHostReplicaSetRequest {
    std::string api_base_url{};
    Field<std::string> client_version{};
    std::uint64_t expires_at{};
    std::string host_name{};
    std::string install_token{};
    friend bool operator==(const CloudHostReplicaSetRequest&, const CloudHostReplicaSetRequest&) = default;
};

struct CloudHostReplicaStatusRequest {
    friend bool operator==(const CloudHostReplicaStatusRequest&, const CloudHostReplicaStatusRequest&) = default;
};

struct CloudInboxChangedEvent {
    std::optional<std::string> account{};
    std::optional<JsonValue> entries{};
    std::uint64_t seq{};
    std::string transaction{};
    friend bool operator==(const CloudInboxChangedEvent&, const CloudInboxChangedEvent&) = default;
};

struct CloudInboxListRequest {
    Field<std::string> cursor{};
    std::optional<bool> include_archived{};
    Field<std::uint32_t> limit{};
    friend bool operator==(const CloudInboxListRequest&, const CloudInboxListRequest&) = default;
};

struct CloudInboxOpRequest {
    std::string conversation{};
    std::string idempotency_key{};
    std::optional<JsonValue> op{};
    friend bool operator==(const CloudInboxOpRequest&, const CloudInboxOpRequest&) = default;
};

struct CloudInboxResetEvent {
    std::optional<std::string> account{};
    std::uint64_t seq{};
    friend bool operator==(const CloudInboxResetEvent&, const CloudInboxResetEvent&) = default;
};

struct CloudInboxSubscribeRequest {
    friend bool operator==(const CloudInboxSubscribeRequest&, const CloudInboxSubscribeRequest&) = default;
};

struct CloudInboxUnsubscribeRequest {
    friend bool operator==(const CloudInboxUnsubscribeRequest&, const CloudInboxUnsubscribeRequest&) = default;
};

struct CloudMuxAckRequest {
    std::string conversation{};
    std::uint64_t seq{};
    friend bool operator==(const CloudMuxAckRequest&, const CloudMuxAckRequest&) = default;
};

struct CloudMuxResyncedEvent {
    std::optional<std::string> account{};
    std::optional<JsonValue> pending{};
    std::uint64_t seq{};
    friend bool operator==(const CloudMuxResyncedEvent&, const CloudMuxResyncedEvent&) = default;
};

struct CloudMuxSubscribeRequest {
    friend bool operator==(const CloudMuxSubscribeRequest&, const CloudMuxSubscribeRequest&) = default;
};

struct CloudMuxUnsubscribeRequest {
    friend bool operator==(const CloudMuxUnsubscribeRequest&, const CloudMuxUnsubscribeRequest&) = default;
};

struct CloudMuxWakeEvent {
    std::optional<std::string> account{};
    std::uint64_t seq{};
    std::optional<JsonValue> wakes{};
    friend bool operator==(const CloudMuxWakeEvent&, const CloudMuxWakeEvent&) = default;
};

struct CloudParticipantAvatarGetRequest {
    Field<std::string> conversation{};
    std::string participant_id{};
    friend bool operator==(const CloudParticipantAvatarGetRequest&, const CloudParticipantAvatarGetRequest&) = default;
};

struct CloudRequestsListRequest {
    friend bool operator==(const CloudRequestsListRequest&, const CloudRequestsListRequest&) = default;
};

struct CloudSelfhostInfoRequest {
    friend bool operator==(const CloudSelfhostInfoRequest&, const CloudSelfhostInfoRequest&) = default;
};

struct CloudSessionClearRequest {
    friend bool operator==(const CloudSessionClearRequest&, const CloudSessionClearRequest&) = default;
};

struct CloudSessionNeededEvent {
    Field<std::uint64_t> expires_at{};
    std::string reason{};
    friend bool operator==(const CloudSessionNeededEvent&, const CloudSessionNeededEvent&) = default;
};

struct CloudSessionSetRequest {
    std::optional<std::string> access_token{};
    std::string api_base_url{};
    Field<std::string> auth{};
    Field<std::string> client_version{};
    std::optional<std::uint64_t> expires_at{};
    friend bool operator==(const CloudSessionSetRequest&, const CloudSessionSetRequest&) = default;
};

struct CloudSessionStatusRequest {
    friend bool operator==(const CloudSessionStatusRequest&, const CloudSessionStatusRequest&) = default;
};

struct CloudSubscriptionStateEvent {
    std::optional<std::string> account{};
    Field<std::string> conversation{};
    Field<std::string> reason{};
    std::string scope{};
    std::string state{};
    friend bool operator==(const CloudSubscriptionStateEvent&, const CloudSubscriptionStateEvent&) = default;
};

struct ColorHex {
    std::string value{};
    friend bool operator==(const ColorHex&, const ColorHex&) = default;
};

enum class CursorStyle {
    block,
    underline,
    bar,
};

struct TerminalColorOverrides {
    std::optional<ColorHex> bg{};
    std::optional<ColorHex> cursor{};
    std::optional<ColorHex> fg{};
    friend bool operator==(const TerminalColorOverrides&, const TerminalColorOverrides&) = default;
};

struct ColorsChangedEvent {
    std::optional<ColorHex> bg{};
    Field<ColorHex> cursor{};
    Field<bool> cursor_blink{};
    Field<CursorStyle> cursor_style{};
    std::optional<ColorHex> fg{};
    std::optional<TerminalColorOverrides> overrides{};
    std::optional<std::map<std::string, ColorHex, std::less<>>> palette{};
    std::optional<ColorHex> selection_bg{};
    std::optional<ColorHex> selection_fg{};
    std::optional<Id> surface{};
    friend bool operator==(const ColorsChangedEvent&, const ColorsChangedEvent&) = default;
};

enum class ColumnDockEdge {
    left,
    right,
    top,
    bottom,
};

enum class ColumnDockMode {
    docked,
    overlay,
};

enum class ColumnDockRole {
    agent_chat,
};

struct ColumnDock {
    std::optional<bool> allow_tabs{};
    ColumnDockEdge edge{};
    ColumnDockMode mode{};
    std::optional<bool> permanent{};
    std::optional<bool> pinned{};
    std::optional<ColumnDockRole> role{};
    Json::Object additional_properties{};
    friend bool operator==(const ColumnDock&, const ColumnDock&) = default;
};

enum class ColumnMoveDirection {
    left,
    right,
};

struct ColumnPin {
    std::string edge{};
    std::string mode{};
    Field<std::string> role{};
    friend bool operator==(const ColumnPin&, const ColumnPin&) = default;
};

enum class ColumnSide {
    left,
    right,
};

struct ComputerUseApprovalsRequest {
    std::string action{};
    Field<std::string> answer{};
    Field<std::string> app_id{};
    Field<std::uint64_t> id{};
    friend bool operator==(const ComputerUseApprovalsRequest&, const ComputerUseApprovalsRequest&) = default;
};

struct ComputerUseConfigRequest {
    std::optional<JsonValue> config{};
    friend bool operator==(const ComputerUseConfigRequest&, const ComputerUseConfigRequest&) = default;
};

struct ComputerUseEndpointRequest {
    friend bool operator==(const ComputerUseEndpointRequest&, const ComputerUseEndpointRequest&) = default;
};

struct ConfigReloadRequestedEvent {
    friend bool operator==(const ConfigReloadRequestedEvent&, const ConfigReloadRequestedEvent&) = default;
};

struct ConversationAgentTokenRequest {
    std::string participant{};
    friend bool operator==(const ConversationAgentTokenRequest&, const ConversationAgentTokenRequest&) = default;
};

struct ConversationAgentTokenResult {
    std::string participant{};
    std::string token{};
    friend bool operator==(const ConversationAgentTokenResult&, const ConversationAgentTokenResult&) = default;
};

struct ConversationAttachmentLinkRequest {
    std::string conversation{};
    std::string hash{};
    Field<std::string> name{};
    Field<std::string> variant{};
    friend bool operator==(const ConversationAttachmentLinkRequest&, const ConversationAttachmentLinkRequest&) = default;
};

struct ConversationAttachmentLinkResult {
    std::uint64_t expires_in_ms{};
    std::string path{};
    friend bool operator==(const ConversationAttachmentLinkResult&, const ConversationAttachmentLinkResult&) = default;
};

struct ConversationAttachmentReadRequest {
    std::string conversation{};
    std::string hash{};
    Field<std::uint64_t> length{};
    Field<std::uint64_t> offset{};
    Field<std::string> variant{};
    friend bool operator==(const ConversationAttachmentReadRequest&, const ConversationAttachmentReadRequest&) = default;
};

struct ConversationAttachmentReadResult {
    std::uint64_t byte_count{};
    std::string data{};
    bool eof{};
    std::string hash{};
    std::string mime_type{};
    std::uint64_t offset{};
    friend bool operator==(const ConversationAttachmentReadResult&, const ConversationAttachmentReadResult&) = default;
};

struct ConversationAttachmentUploadRequest {
    Field<std::uint64_t> byte_count{};
    Field<std::string> conversation{};
    Field<std::string> data{};
    Field<std::uint64_t> duration_ms{};
    Field<std::uint32_t> height{};
    Field<std::string> mime_type{};
    Field<std::string> name{};
    Field<std::uint64_t> offset{};
    std::string op{};
    Field<std::string> piece{};
    Field<JsonValue> poster{};
    Field<JsonValue> preview{};
    Field<std::string> sha256{};
    Field<std::string> upload{};
    Field<std::uint32_t> width{};
    friend bool operator==(const ConversationAttachmentUploadRequest&, const ConversationAttachmentUploadRequest&) = default;
};

struct ConversationAttachmentUploadResultStoredPoster {
    std::uint64_t byte_count{};
    std::string hash{};
    std::string mime_type{};
    friend bool operator==(const ConversationAttachmentUploadResultStoredPoster&, const ConversationAttachmentUploadResultStoredPoster&) = default;
};

struct ConversationAttachmentUploadResultStoredPreview {
    std::uint64_t byte_count{};
    std::string hash{};
    std::string mime_type{};
    friend bool operator==(const ConversationAttachmentUploadResultStoredPreview&, const ConversationAttachmentUploadResultStoredPreview&) = default;
};

struct ConversationAttachmentUploadResultStored {
    std::uint64_t byte_count{};
    std::string hash{};
    std::string mime_type{};
    Field<ConversationAttachmentUploadResultStoredPoster> poster{};
    Field<ConversationAttachmentUploadResultStoredPreview> preview{};
    friend bool operator==(const ConversationAttachmentUploadResultStored&, const ConversationAttachmentUploadResultStored&) = default;
};

struct ConversationAttachmentUploadResult {
    Field<std::vector<std::string>> needs{};
    Field<std::uint64_t> received{};
    Field<ConversationAttachmentUploadResultStored> stored{};
    Field<std::string> upload{};
    friend bool operator==(const ConversationAttachmentUploadResult&, const ConversationAttachmentUploadResult&) = default;
};

struct ConversationBindRequest {
    std::string participant{};
    std::string token{};
    friend bool operator==(const ConversationBindRequest&, const ConversationBindRequest&) = default;
};

struct ConversationBindResult {
    std::string participant{};
    friend bool operator==(const ConversationBindResult&, const ConversationBindResult&) = default;
};

struct ConversationTextRun {
    std::uint32_t length{};
    std::optional<std::string> link{};
    std::optional<std::string> mention{};
    std::uint32_t start{};
    friend bool operator==(const ConversationTextRun&, const ConversationTextRun&) = default;
};

struct ConversationPart {
    std::optional<std::string> host{};
    std::optional<JsonValue> preview{};
    std::optional<std::vector<ConversationTextRun>> runs{};
    std::optional<std::string> session{};
    std::optional<std::string> status{};
    std::optional<std::string> text{};
    std::string type{};
    Json::Object additional_properties{};
    friend bool operator==(const ConversationPart&, const ConversationPart&) = default;
};

struct ConversationPartRef {
    std::string message_id{};
    std::uint32_t part_index{};
    friend bool operator==(const ConversationPartRef&, const ConversationPartRef&) = default;
};

struct ConversationReactionKind {
    std::optional<std::string> emoji{};
    std::optional<std::string> tapback{};
    Json::Object additional_properties{};
    friend bool operator==(const ConversationReactionKind&, const ConversationReactionKind&) = default;
};

struct ConversationReaction {
    std::string at{};
    std::string author{};
    ConversationReactionKind kind{};
    std::uint32_t part_index{};
    friend bool operator==(const ConversationReaction&, const ConversationReaction&) = default;
};

struct ConversationThreadResolution {
    std::string at{};
    std::string by{};
    std::uint64_t seq{};
    friend bool operator==(const ConversationThreadResolution&, const ConversationThreadResolution&) = default;
};

struct ConversationThreadState {
    std::optional<std::string> owner{};
    std::optional<ConversationThreadResolution> resolved{};
    std::optional<std::string> title{};
    friend bool operator==(const ConversationThreadState&, const ConversationThreadState&) = default;
};

struct ConversationMessage {
    std::optional<std::vector<std::string>> answers{};
    std::optional<std::vector<std::string>> answers_pending{};
    std::string author{};
    std::string client_msg_id{};
    std::string conversation{};
    std::string created_at{};
    std::optional<std::string> edited_at{};
    std::string id{};
    std::vector<ConversationPart> parts{};
    std::vector<ConversationReaction> reactions{};
    std::optional<ConversationPartRef> reply_to{};
    std::optional<std::string> retracted_at{};
    std::uint64_t seq{};
    std::optional<ConversationThreadState> thread{};
    std::optional<std::string> thread_root{};
    friend bool operator==(const ConversationMessage&, const ConversationMessage&) = default;
};

struct ConversationParticipant {
    std::optional<std::string> acp_session{};
    std::optional<std::string> agent_class{};
    std::string display_name{};
    std::string id{};
    std::string kind{};
    friend bool operator==(const ConversationParticipant&, const ConversationParticipant&) = default;
};

struct ConversationSummary {
    std::string created_at{};
    std::string id{};
    std::optional<ConversationMessage> last_message{};
    std::uint64_t last_seq{};
    std::optional<bool> marked_unread{};
    std::string owner{};
    std::vector<ConversationParticipant> participants{};
    std::optional<std::uint64_t> pin_position{};
    std::optional<bool> pinned{};
    std::map<std::string, std::uint64_t, std::less<>> read_cursors{};
    std::uint64_t rev{};
    std::string title{};
    std::string updated_at{};
    friend bool operator==(const ConversationSummary&, const ConversationSummary&) = default;
};

struct ConversationChange {
    std::optional<ConversationSummary> conversation{};
    std::string kind{};
    std::optional<ConversationMessage> message{};
    std::optional<std::string> participant{};
    std::optional<std::uint64_t> seq{};
    Json::Object additional_properties{};
    friend bool operator==(const ConversationChange&, const ConversationChange&) = default;
};

struct ConversationChangedEvent {
    std::optional<JsonValue> change{};
    std::string conversation{};
    std::uint64_t rev{};
    std::optional<std::string> transaction{};
    friend bool operator==(const ConversationChangedEvent&, const ConversationChangedEvent&) = default;
};

struct ConversationCreateRequest {
    Field<std::string> actor{};
    std::string idempotency_key{};
    std::optional<JsonValue> participants{};
    std::string title{};
    friend bool operator==(const ConversationCreateRequest&, const ConversationCreateRequest&) = default;
};

struct ConversationCreateResult {
    ConversationSummary conversation{};
    bool replayed{};
    friend bool operator==(const ConversationCreateResult&, const ConversationCreateResult&) = default;
};

struct ConversationDraftEvent {
    std::string conversation{};
    JsonValue item{};
    std::string participant{};
    friend bool operator==(const ConversationDraftEvent&, const ConversationDraftEvent&) = default;
};

struct ConversationDraftRequest {
    std::string conversation{};
    bool done{};
    bool fresh{};
    Field<std::string> harness{};
    std::string kind{};
    std::uint64_t segment{};
    std::uint64_t seq{};
    std::string text{};
    Field<bool> truncated{};
    std::string turn{};
    friend bool operator==(const ConversationDraftRequest&, const ConversationDraftRequest&) = default;
};

struct ConversationDraftResult {
    bool published{};
    friend bool operator==(const ConversationDraftResult&, const ConversationDraftResult&) = default;
};

struct ConversationHistoryRequest {
    std::uint64_t before_seq{};
    std::string conversation{};
    std::uint32_t limit{};
    friend bool operator==(const ConversationHistoryRequest&, const ConversationHistoryRequest&) = default;
};

enum class ConversationThreadStatus {
    open,
    resolved,
};

struct ConversationThreadSummary {
    std::vector<std::string> authors{};
    std::optional<std::string> last_reply_at{};
    std::optional<std::uint64_t> last_reply_seq{};
    std::optional<std::string> owner{};
    std::uint64_t reply_count{};
    std::optional<std::string> resolved_at{};
    std::optional<std::string> resolved_by{};
    std::string root{};
    std::optional<ConversationThreadStatus> status{};
    std::optional<std::string> title{};
    friend bool operator==(const ConversationThreadSummary&, const ConversationThreadSummary&) = default;
};

struct ConversationHistoryResult {
    std::vector<ConversationMessage> messages{};
    std::optional<std::vector<ConversationThreadSummary>> threads{};
    friend bool operator==(const ConversationHistoryResult&, const ConversationHistoryResult&) = default;
};

struct ConversationImportMessage {
    std::string author{};
    std::string client_msg_id{};
    std::string created_at{};
    Field<std::string> id{};
    std::vector<ConversationPart> parts{};
    friend bool operator==(const ConversationImportMessage&, const ConversationImportMessage&) = default;
};

struct ConversationImportRequest {
    std::string conversation{};
    std::vector<ConversationImportMessage> messages{};
    friend bool operator==(const ConversationImportRequest&, const ConversationImportRequest&) = default;
};

struct ConversationImportResult {
    ConversationSummary conversation{};
    std::vector<std::uint64_t> imported{};
    std::uint64_t skipped{};
    friend bool operator==(const ConversationImportResult&, const ConversationImportResult&) = default;
};

struct ConversationInboxChangedEvent {
    std::string conversation{};
    bool marked_unread{};
    std::string participant{};
    std::optional<std::uint64_t> pin_position{};
    bool pinned{};
    friend bool operator==(const ConversationInboxChangedEvent&, const ConversationInboxChangedEvent&) = default;
};

struct ConversationInboxOpRequest {
    std::string conversation{};
    std::optional<JsonValue> op{};
    Field<std::string> op_id{};
    friend bool operator==(const ConversationInboxOpRequest&, const ConversationInboxOpRequest&) = default;
};

struct ConversationInboxOpResult {
    std::string conversation{};
    bool marked_unread{};
    std::string participant{};
    std::optional<std::uint64_t> pin_position{};
    bool pinned{};
    friend bool operator==(const ConversationInboxOpResult&, const ConversationInboxOpResult&) = default;
};

struct ConversationLinkResolveRequest {
    std::string url{};
    friend bool operator==(const ConversationLinkResolveRequest&, const ConversationLinkResolveRequest&) = default;
};

struct ConversationLinkResolveResult {
    ConversationSummary conversation{};
    std::optional<ConversationMessage> message{};
    std::vector<std::string> path{};
    std::optional<std::string> thread_root{};
    std::optional<bool> truncated{};
    std::string url{};
    friend bool operator==(const ConversationLinkResolveResult&, const ConversationLinkResolveResult&) = default;
};

struct ConversationListRequest {
    friend bool operator==(const ConversationListRequest&, const ConversationListRequest&) = default;
};

struct ConversationListResult {
    std::vector<ConversationSummary> conversations{};
    friend bool operator==(const ConversationListResult&, const ConversationListResult&) = default;
};

struct ConversationLiveEvent {
    std::string conversation{};
    std::optional<JsonValue> frame{};
    friend bool operator==(const ConversationLiveEvent&, const ConversationLiveEvent&) = default;
};

struct ConversationLivePublishRequest {
    std::string conversation{};
    std::optional<JsonValue> frame{};
    friend bool operator==(const ConversationLivePublishRequest&, const ConversationLivePublishRequest&) = default;
};

struct ConversationLiveRequest {
    std::string conversation{};
    friend bool operator==(const ConversationLiveRequest&, const ConversationLiveRequest&) = default;
};

struct ConversationLiveResult {
    std::string conversation{};
    std::vector<JsonValue> runs{};
    friend bool operator==(const ConversationLiveResult&, const ConversationLiveResult&) = default;
};

struct ConversationOpRequest {
    Field<std::string> actor{};
    std::string conversation{};
    std::string idempotency_key{};
    std::optional<JsonValue> op{};
    Field<std::string> transaction{};
    friend bool operator==(const ConversationOpRequest&, const ConversationOpRequest&) = default;
};

struct ConversationOpResult {
    ConversationChange change{};
    bool replayed{};
    std::uint64_t rev{};
    std::optional<std::uint64_t> seq{};
    std::optional<std::string> transaction{};
    friend bool operator==(const ConversationOpResult&, const ConversationOpResult&) = default;
};

struct ConversationRunAppendRequest {
    std::string conversation{};
    std::optional<JsonValue> run{};
    std::optional<std::vector<JsonValue>> steps{};
    friend bool operator==(const ConversationRunAppendRequest&, const ConversationRunAppendRequest&) = default;
};

struct ConversationRunAppendResult {
    std::optional<JsonValue> run{};
    std::vector<JsonValue> steps{};
    friend bool operator==(const ConversationRunAppendResult&, const ConversationRunAppendResult&) = default;
};

struct ConversationRunChangedEvent {
    std::string conversation{};
    std::optional<JsonValue> run{};
    std::vector<JsonValue> steps{};
    friend bool operator==(const ConversationRunChangedEvent&, const ConversationRunChangedEvent&) = default;
};

struct ConversationRunRequest {
    std::optional<std::uint64_t> after_rev{};
    std::string conversation{};
    Field<std::uint32_t> limit{};
    std::string run{};
    friend bool operator==(const ConversationRunRequest&, const ConversationRunRequest&) = default;
};

struct ConversationRunResult {
    bool has_more{};
    std::optional<JsonValue> run{};
    std::vector<JsonValue> steps{};
    friend bool operator==(const ConversationRunResult&, const ConversationRunResult&) = default;
};

struct ConversationRunsRequest {
    Field<std::vector<std::string>> answers{};
    Field<std::uint64_t> before_started_at{};
    std::string conversation{};
    Field<std::uint32_t> limit{};
    Field<std::vector<std::string>> turns{};
    friend bool operator==(const ConversationRunsRequest&, const ConversationRunsRequest&) = default;
};

struct ConversationRunsResult {
    bool has_more{};
    std::vector<JsonValue> runs{};
    friend bool operator==(const ConversationRunsResult&, const ConversationRunsResult&) = default;
};

struct ConversationScheduledChangedEvent {
    std::string conversation{};
    std::string participant{};
    std::optional<JsonValue> removed{};
    std::optional<JsonValue> scheduled{};
    friend bool operator==(const ConversationScheduledChangedEvent&, const ConversationScheduledChangedEvent&) = default;
};

struct ConversationScheduledListRequest {
    Field<std::string> conversation{};
    friend bool operator==(const ConversationScheduledListRequest&, const ConversationScheduledListRequest&) = default;
};

struct ConversationScheduledListResult {
    std::vector<JsonValue> scheduled{};
    friend bool operator==(const ConversationScheduledListResult&, const ConversationScheduledListResult&) = default;
};

struct ConversationScheduledOpRequest {
    std::optional<JsonValue> op{};
    friend bool operator==(const ConversationScheduledOpRequest&, const ConversationScheduledOpRequest&) = default;
};

struct ConversationScheduledOpResult {
    std::optional<JsonValue> change{};
    std::optional<JsonValue> removed{};
    std::optional<bool> replayed{};
    std::optional<std::uint64_t> rev{};
    Field<JsonValue> scheduled{};
    friend bool operator==(const ConversationScheduledOpResult&, const ConversationScheduledOpResult&) = default;
};

struct ConversationSearchHit {
    std::string author{};
    std::string conversation{};
    std::string created_at{};
    std::string message_id{};
    std::uint64_t seq{};
    std::string snippet{};
    std::string title{};
    friend bool operator==(const ConversationSearchHit&, const ConversationSearchHit&) = default;
};

struct ConversationSearchRequest {
    std::uint32_t limit{};
    std::string query{};
    friend bool operator==(const ConversationSearchRequest&, const ConversationSearchRequest&) = default;
};

struct ConversationSearchResult {
    std::vector<ConversationSearchHit> hits{};
    friend bool operator==(const ConversationSearchResult&, const ConversationSearchResult&) = default;
};

struct ConversationSnapshotRequest {
    std::string conversation{};
    std::uint32_t tail{};
    friend bool operator==(const ConversationSnapshotRequest&, const ConversationSnapshotRequest&) = default;
};

struct ConversationSnapshotResult {
    ConversationSummary conversation{};
    std::vector<ConversationMessage> messages{};
    std::optional<std::vector<ConversationThreadSummary>> threads{};
    friend bool operator==(const ConversationSnapshotResult&, const ConversationSnapshotResult&) = default;
};

enum class SplitSizingPolicy {
    even,
    halve,
};

struct ConversationTabSplit {
    Field<Id> around{};
    std::string direction{};
    Field<std::string> pane_id{};
    Field<SplitSizingPolicy> sizing{};
    Field<std::string> split_id{};
    friend bool operator==(const ConversationTabSplit&, const ConversationTabSplit&) = default;
};

struct ConversationThreadRequest {
    std::optional<std::uint64_t> after_seq{};
    std::string conversation{};
    Field<std::uint32_t> limit{};
    std::string root{};
    friend bool operator==(const ConversationThreadRequest&, const ConversationThreadRequest&) = default;
};

struct ConversationThreadResult {
    bool has_more{};
    std::vector<ConversationMessage> replies{};
    ConversationMessage root{};
    ConversationThreadSummary thread{};
    friend bool operator==(const ConversationThreadResult&, const ConversationThreadResult&) = default;
};

struct ConversationTypingEvent {
    std::string conversation{};
    bool on{};
    std::string participant{};
    friend bool operator==(const ConversationTypingEvent&, const ConversationTypingEvent&) = default;
};

struct ConversationTypingRequest {
    Field<std::string> actor{};
    std::string conversation{};
    bool on{};
    friend bool operator==(const ConversationTypingRequest&, const ConversationTypingRequest&) = default;
};

enum class CopyRequestMode {
    screen,
    selection,
    scrollback,
};

struct CopyRequest {
    CopyRequestMode mode{};
    Id surface{};
    friend bool operator==(const CopyRequest&, const CopyRequest&) = default;
};

enum class CopyResultMode {
    screen,
    selection,
    scrollback,
};

struct CopyResult {
    CopyResultMode mode{};
    std::string text{};
    friend bool operator==(const CopyResult&, const CopyResult&) = default;
};

struct CreateBookmarkRequest {
    Field<std::string> bookmark{};
    std::string browser_profile_id{};
    Field<std::uint64_t> created_ms{};
    Field<std::string> favicon_key{};
    Field<std::uint64_t> index{};
    std::string kind{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    std::string parent{};
    Field<std::string> source_key{};
    std::string title{};
    Field<std::string> url{};
    friend bool operator==(const CreateBookmarkRequest&, const CreateBookmarkRequest&) = default;
};

struct CreateBrowserProfileRequest {
    Field<std::string> browser_profile{};
    Field<std::string> color{};
    Field<std::string> icon{};
    Field<std::uint64_t> index{};
    std::string name{};
    Field<JsonValue> source{};
    friend bool operator==(const CreateBrowserProfileRequest&, const CreateBrowserProfileRequest&) = default;
};

struct CreatePersonalGroupRequest {
    std::optional<bool> collapsed{};
    Field<std::string> color{};
    Field<std::string> group{};
    Field<std::uint64_t> index{};
    std::string name{};
    Field<std::string> profile{};
    friend bool operator==(const CreatePersonalGroupRequest&, const CreatePersonalGroupRequest&) = default;
};

struct CreateProfileRequest {
    Field<std::string> browser_profile_id{};
    Field<std::string> color{};
    Field<std::string> default_session_id{};
    Field<JsonValue> defaults{};
    Field<std::vector<std::string>> follows{};
    Field<std::string> icon{};
    Field<std::uint64_t> index{};
    std::string name{};
    Field<std::string> profile{};
    Field<std::string> theme{};
    friend bool operator==(const CreateProfileRequest&, const CreateProfileRequest&) = default;
};

struct CreateScreenGroupRequest {
    Field<std::string> color{};
    Field<std::string> name{};
    std::vector<Id> screens{};
    friend bool operator==(const CreateScreenGroupRequest&, const CreateScreenGroupRequest&) = default;
};

struct ResourceSelectors {
    Field<std::string> agent{};
    Field<std::string> browser{};
    Field<std::string> client{};
    Field<std::string> frontend_projection{};
    Field<std::string> machine{};
    Field<std::string> notification{};
    Field<std::string> pairing_request{};
    Field<std::string> pane{};
    Field<std::string> screen{};
    Field<std::string> session{};
    Field<std::string> sidebar_view{};
    Field<std::string> split{};
    Field<std::string> stream{};
    Field<std::string> tab{};
    Field<std::string> terminal{};
    Field<std::string> workspace{};
    friend bool operator==(const ResourceSelectors&, const ResourceSelectors&) = default;
};

struct CreateSurfaceWithReceiptRequest {
    Field<std::vector<std::string>> argv{};
    Field<std::uint16_t> cols{};
    Field<std::string> cwd{};
    Field<std::string> idempotency_key{};
    std::string operation{};
    std::string origin{};
    Field<Id> pane{};
    std::string receipt{};
    Field<std::uint16_t> rows{};
    std::optional<std::vector<ResourceSelectors>> selector_fallbacks{};
    Field<ResourceSelectors> selectors{};
    Field<std::string> url{};
    Field<float> width{};
    Field<Id> workspace{};
    friend bool operator==(const CreateSurfaceWithReceiptRequest&, const CreateSurfaceWithReceiptRequest&) = default;
};

struct CreateTabGroupRequest {
    Field<std::string> color{};
    Field<std::string> group{};
    Field<std::string> name{};
    std::vector<TabRef> surfaces{};
    Field<std::string> transaction{};
    friend bool operator==(const CreateTabGroupRequest&, const CreateTabGroupRequest&) = default;
};

struct CreateTerminalRequest {
    Field<std::vector<std::string>> argv{};
    Field<std::uint16_t> cols{};
    Field<std::string> command{};
    std::optional<bool> create_workspace{};
    Field<std::string> cwd{};
    std::optional<bool> detached{};
    Field<std::map<std::string, std::string, std::less<>>> env{};
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_revision{};
    std::optional<bool> keep{};
    Field<std::string> key{};
    Field<std::string> mutation_id{};
    Field<std::string> name{};
    Field<std::string> origin{};
    Field<std::uint16_t> rows{};
    Field<std::vector<std::string>> shell_args{};
    Field<std::string> terminal_id{};
    Field<Id> workspace{};
    Field<std::string> workspace_name{};
    friend bool operator==(const CreateTerminalRequest&, const CreateTerminalRequest&) = default;
};

struct CreateWorkspaceGroupRequest {
    std::optional<bool> collapsed{};
    Field<std::string> color{};
    Field<std::string> group{};
    Field<std::uint64_t> index{};
    std::string name{};
    friend bool operator==(const CreateWorkspaceGroupRequest&, const CreateWorkspaceGroupRequest&) = default;
};

enum class CreateWorkspaceRequestKind {
    normal,
    dock,
};

enum class NameSource {
    user,
    auto_,
};

struct WorkspaceFirstTabBrowser {
    std::optional<bool> activate{};
    Field<std::uint16_t> cols{};
    std::string engine{};
    Field<std::string> favicon_url{};
    Field<std::string> idempotency_key{};
    Field<std::string> owner{};
    Field<std::string> profile_id{};
    Field<std::uint16_t> rows{};
    Field<std::string> title{};
    std::string url{};
    friend bool operator==(const WorkspaceFirstTabBrowser&, const WorkspaceFirstTabBrowser&) = default;
};

struct WorkspaceFirstTab {
    using Variant = std::variant<WorkspaceFirstTabBrowser>;
    Variant value{};
    friend bool operator==(const WorkspaceFirstTab&, const WorkspaceFirstTab&) = default;
};

struct CreateWorkspaceRequest {
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_revision{};
    Field<WorkspaceFirstTab> first_tab{};
    Field<std::string> key{};
    Field<CreateWorkspaceRequestKind> kind{};
    Field<std::string> mutation_id{};
    Field<std::string> name{};
    Field<NameSource> name_source{};
    Field<std::string> origin{};
    friend bool operator==(const CreateWorkspaceRequest&, const CreateWorkspaceRequest&) = default;
};

struct DaemonShutdownEvent {
    std::optional<bool> restart{};
    friend bool operator==(const DaemonShutdownEvent&, const DaemonShutdownEvent&) = default;
};

struct DeadPane {
    Id id{};
    friend bool operator==(const DeadPane&, const DeadPane&) = default;
};

struct DeleteBookmarkRequest {
    std::string bookmark{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    friend bool operator==(const DeleteBookmarkRequest&, const DeleteBookmarkRequest&) = default;
};

struct DeleteBookmarkResult {
    std::vector<std::string> deleted{};
    bool replayed{};
    Json::Object additional_properties{};
    friend bool operator==(const DeleteBookmarkResult&, const DeleteBookmarkResult&) = default;
};

struct DeleteBrowserProfileRequest {
    std::string browser_profile{};
    friend bool operator==(const DeleteBrowserProfileRequest&, const DeleteBrowserProfileRequest&) = default;
};

struct DeletePersonalGroupRequest {
    std::string group{};
    friend bool operator==(const DeletePersonalGroupRequest&, const DeletePersonalGroupRequest&) = default;
};

struct DeleteProfileRequest {
    Field<std::string> move_to{};
    std::string profile{};
    friend bool operator==(const DeleteProfileRequest&, const DeleteProfileRequest&) = default;
};

struct DeleteSavedScreenGroupRequest {
    std::string saved{};
    friend bool operator==(const DeleteSavedScreenGroupRequest&, const DeleteSavedScreenGroupRequest&) = default;
};

struct DeleteSavedTabGroupRequest {
    std::string saved{};
    friend bool operator==(const DeleteSavedTabGroupRequest&, const DeleteSavedTabGroupRequest&) = default;
};

struct DeleteSavedTabGroupResult {
    bool deleted{};
    std::string saved{};
    Json::Object additional_properties{};
    friend bool operator==(const DeleteSavedTabGroupResult&, const DeleteSavedTabGroupResult&) = default;
};

struct DeleteTerminalCommandsRequest {
    std::optional<bool> all{};
    Field<std::vector<std::string>> ids{};
    Field<std::string> started_since_ms{};
    friend bool operator==(const DeleteTerminalCommandsRequest&, const DeleteTerminalCommandsRequest&) = default;
};

struct DeleteWorkspaceGroupRequest {
    std::string group{};
    friend bool operator==(const DeleteWorkspaceGroupRequest&, const DeleteWorkspaceGroupRequest&) = default;
};

struct DescribeApiRequest {
    friend bool operator==(const DescribeApiRequest&, const DescribeApiRequest&) = default;
};

struct DetachAttachedViewRequest {
    Field<std::string> lease{};
    Id surface{};
    Field<std::string> view{};
    friend bool operator==(const DetachAttachedViewRequest&, const DetachAttachedViewRequest&) = default;
};

struct DetachClientTarget {
    Json value{};
    friend bool operator==(const DetachClientTarget&, const DetachClientTarget&) = default;
};

struct DetachClientRequest {
    Field<SizeDetachActor> by{};
    DetachClientTarget client{};
    Field<Id> surface{};
    friend bool operator==(const DetachClientRequest&, const DetachClientRequest&) = default;
};

enum class DetachReason {
    network,
    disconnected_by,
    host_shutdown,
    superseded,
};

struct DetachedEvent {
    std::optional<SizeDetachActor> by{};
    std::optional<DetachReason> reason{};
    std::optional<std::string> scope{};
    Id surface{};
    std::optional<std::string> view{};
    friend bool operator==(const DetachedEvent&, const DetachedEvent&) = default;
};

struct DeviceSetupRequest {
    std::optional<bool> allow_agents{};
    std::string device{};
    std::optional<bool> dry_run{};
    std::string verb{};
    friend bool operator==(const DeviceSetupRequest&, const DeviceSetupRequest&) = default;
};

struct DeviceSetupStepEvent {
    std::string detail{};
    std::string device{};
    std::string fix{};
    std::string state{};
    std::string step{};
    friend bool operator==(const DeviceSetupStepEvent&, const DeviceSetupStepEvent&) = default;
};

struct EmptyEvent {
    friend bool operator==(const EmptyEvent&, const EmptyEvent&) = default;
};

struct EmptyResult {
    friend bool operator==(const EmptyResult&, const EmptyResult&) = default;
};

struct ExportLayoutRequest {
    Field<Id> screen{};
    friend bool operator==(const ExportLayoutRequest&, const ExportLayoutRequest&) = default;
};

struct ExportedPane {
    Id pane{};
    std::vector<Id> surfaces{};
    friend bool operator==(const ExportedPane&, const ExportedPane&) = default;
};

struct LayoutLeaf {
    Id pane{};
    friend bool operator==(const LayoutLeaf&, const LayoutLeaf&) = default;
};

struct LayoutStack {
    Id expanded{};
    std::vector<Id> panes{};
    friend bool operator==(const LayoutStack&, const LayoutStack&) = default;
};

struct LayoutSplit {
    std::shared_ptr<Layout> a{};
    std::shared_ptr<Layout> b{};
    SplitDirection dir{};
    float ratio{};
    std::optional<Id> split{};
    std::optional<std::string> split_id{};
    friend bool operator==(const LayoutSplit&, const LayoutSplit&) = default;
};

struct Layout {
    using Variant = std::variant<LayoutLeaf, LayoutSplit, LayoutStack>;
    Variant value{};
    friend bool operator==(const Layout&, const Layout&) = default;
};

struct ExportLayoutResult {
    Layout layout{};
    std::vector<ExportedPane> panes{};
    friend bool operator==(const ExportLayoutResult&, const ExportLayoutResult&) = default;
};

struct FeedLocalHandoffAbortRequest {
    std::string item{};
    friend bool operator==(const FeedLocalHandoffAbortRequest&, const FeedLocalHandoffAbortRequest&) = default;
};

struct FeedLocalHandoffBeginRequest {
    std::string item{};
    friend bool operator==(const FeedLocalHandoffBeginRequest&, const FeedLocalHandoffBeginRequest&) = default;
};

struct FeedLocalHandoffDoneRequest {
    std::string home{};
    std::string item{};
    friend bool operator==(const FeedLocalHandoffDoneRequest&, const FeedLocalHandoffDoneRequest&) = default;
};

struct FeedLocalListRequest {
    Field<std::string> state{};
    Field<std::string> terminal_id{};
    std::optional<bool> unread{};
    friend bool operator==(const FeedLocalListRequest&, const FeedLocalListRequest&) = default;
};

struct FeedLocalReadRequest {
    std::vector<std::string> items{};
    friend bool operator==(const FeedLocalReadRequest&, const FeedLocalReadRequest&) = default;
};

struct FeedReportsChangedEvent {
    std::uint64_t revision{};
    friend bool operator==(const FeedReportsChangedEvent&, const FeedReportsChangedEvent&) = default;
};

struct FeedViewChangedEvent {
    std::vector<std::string> changed{};
    std::uint64_t revision{};
    friend bool operator==(const FeedViewChangedEvent&, const FeedViewChangedEvent&) = default;
};

struct FloatPaneRequest {
    Field<double> h{};
    Field<std::string> mode{};
    Id pane{};
    Field<std::uint64_t> transaction{};
    Field<double> w{};
    Field<double> x{};
    Field<double> y{};
    friend bool operator==(const FloatPaneRequest&, const FloatPaneRequest&) = default;
};

struct FloatingPane {
    double h{};
    Id pane{};
    double w{};
    double x{};
    double y{};
    friend bool operator==(const FloatingPane&, const FloatingPane&) = default;
};

struct FlushLaunchSnapshotRequest {
    friend bool operator==(const FlushLaunchSnapshotRequest&, const FlushLaunchSnapshotRequest&) = default;
};

struct FlushLaunchSnapshotResult {
    bool flushed{};
    friend bool operator==(const FlushLaunchSnapshotResult&, const FlushLaunchSnapshotResult&) = default;
};

enum class PaneDirection {
    left,
    right,
    up,
    down,
};

struct FocusDirectionRequest {
    PaneDirection dir{};
    Field<Id> pane{};
    friend bool operator==(const FocusDirectionRequest&, const FocusDirectionRequest&) = default;
};

struct FocusDirectionResult {
    Id pane{};
    friend bool operator==(const FocusDirectionResult&, const FocusDirectionResult&) = default;
};

struct FocusPaneRequest {
    Id pane{};
    friend bool operator==(const FocusPaneRequest&, const FocusPaneRequest&) = default;
};

struct ForgetSessionRequest {
    std::optional<bool> force{};
    std::string session_id{};
    friend bool operator==(const ForgetSessionRequest&, const ForgetSessionRequest&) = default;
};

struct FrameEvent {
    Base64 data{};
    std::uint32_t height{};
    std::uint64_t seq{};
    Id surface{};
    std::uint32_t width{};
    friend bool operator==(const FrameEvent&, const FrameEvent&) = default;
};

enum class FrontendFocusTarget {
    pane,
    machine_rail,
    workspace_rail,
    tabs_rail,
    projection_rail,
};

struct FrontendJournalEventFocus {
    Field<std::string> content_id{};
    std::string event_id{};
    std::string frontend_projection_id{};
    std::string generation{};
    Field<std::string> pane_id{};
    Field<std::string> screen_id{};
    Field<std::string> tab_id{};
    FrontendFocusTarget target{};
    Field<std::string> workspace_id{};
    friend bool operator==(const FrontendJournalEventFocus&, const FrontendJournalEventFocus&) = default;
};

struct FrontendJournalEventResize {
    std::uint16_t cell_height{};
    std::uint16_t cell_width{};
    std::uint16_t cols{};
    std::string event_id{};
    std::string frontend_projection_id{};
    std::string generation{};
    std::uint16_t rows{};
    friend bool operator==(const FrontendJournalEventResize&, const FrontendJournalEventResize&) = default;
};

struct FrontendJournalEventViewport {
    std::string event_id{};
    std::string frontend_projection_id{};
    std::string generation{};
    std::uint64_t offset{};
    Field<std::string> screen_id{};
    bool settled{};
    std::uint64_t target{};
    friend bool operator==(const FrontendJournalEventViewport&, const FrontendJournalEventViewport&) = default;
};

struct FrontendJournalEvent {
    using Variant = std::variant<FrontendJournalEventFocus, FrontendJournalEventResize, FrontendJournalEventViewport>;
    Variant value{};
    friend bool operator==(const FrontendJournalEvent&, const FrontendJournalEvent&) = default;
};

struct FrontendProjection {
    std::string frontend{};
    std::optional<JsonValue> projection{};
    std::uint64_t projection_revision{};
    std::optional<bool> replayed{};
    std::uint32_t schema_version{};
    std::string scope{};
    std::string subject_key{};
    friend bool operator==(const FrontendProjection&, const FrontendProjection&) = default;
};

struct FrontendProjectionChangedEvent {
    std::string frontend{};
    std::string mutation_id{};
    std::string origin{};
    std::uint64_t projection_revision{};
    std::string scope{};
    std::string subject_key{};
    friend bool operator==(const FrontendProjectionChangedEvent&, const FrontendProjectionChangedEvent&) = default;
};

struct GetBlobRequest {
    std::string blob{};
    friend bool operator==(const GetBlobRequest&, const GetBlobRequest&) = default;
};

struct GetBrowserProviderRequest {
    friend bool operator==(const GetBrowserProviderRequest&, const GetBrowserProviderRequest&) = default;
};

struct GetCellPixelsRequest {
    friend bool operator==(const GetCellPixelsRequest&, const GetCellPixelsRequest&) = default;
};

struct GetCellPixelsResult {
    std::uint16_t height_px{};
    std::vector<CellPixelSurface> surfaces{};
    std::uint16_t width_px{};
    friend bool operator==(const GetCellPixelsResult&, const GetCellPixelsResult&) = default;
};

struct GetFrontendBrowserHistoryRequest {
    Id surface{};
    friend bool operator==(const GetFrontendBrowserHistoryRequest&, const GetFrontendBrowserHistoryRequest&) = default;
};

struct GetFrontendProjectionRequest {
    std::string frontend{};
    std::string scope{};
    std::string subject_key{};
    friend bool operator==(const GetFrontendProjectionRequest&, const GetFrontendProjectionRequest&) = default;
};

struct GetHostSizePolicyRequest {
    Field<Id> surface{};
    friend bool operator==(const GetHostSizePolicyRequest&, const GetHostSizePolicyRequest&) = default;
};

enum class HostSizeMode {
    smallest,
    mac,
    latest,
    priority,
};

struct HostSizePolicy {
    HostSizeMode mode{};
    std::vector<std::string> order{};
    friend bool operator==(const HostSizePolicy&, const HostSizePolicy&) = default;
};

struct GetHostSizePolicyResult {
    std::vector<std::string> mac_participants{};
    HostSizePolicy policy{};
    friend bool operator==(const GetHostSizePolicyResult&, const GetHostSizePolicyResult&) = default;
};

struct GetSizeStateRequest {
    Id surface{};
    friend bool operator==(const GetSizeStateRequest&, const GetSizeStateRequest&) = default;
};

struct Size {
    std::uint16_t cols{};
    std::uint16_t rows{};
    friend bool operator==(const Size&, const Size&) = default;
};

enum class SizeDeviceKind {
    mac,
    iphone,
    ipad,
    tui,
    browser,
    linux_,
    windows,
    unknown,
};

struct SizeParticipant {
    bool counts{};
    std::optional<bool> counts_override{};
    std::optional<std::string> device_id{};
    SizeDeviceKind device_kind{};
    std::optional<std::string> device_name{};
    std::optional<std::string> display_name{};
    std::string id{};
    std::string priority_key{};
    std::optional<std::string> user_id{};
    std::optional<std::string> via{};
    std::optional<Size> viewport{};
    friend bool operator==(const SizeParticipant&, const SizeParticipant&) = default;
};

enum class SizeMode {
    latest,
    smallest,
    largest,
    priority,
    fixed,
};

struct SizePolicy {
    Field<Size> fixed{};
    std::optional<SizeMode> mode{};
    std::optional<std::vector<std::string>> priority{};
    friend bool operator==(const SizePolicy&, const SizePolicy&) = default;
};

enum class SizeReason {
    latest,
    smallest,
    largest,
    priority,
    fixed,
    held,
    priority_fallback,
};

struct SizeState {
    std::uint16_t cols{};
    std::uint64_t generation{};
    std::vector<std::string> owners{};
    std::vector<SizeParticipant> participants{};
    SizePolicy policy{};
    SizeReason reason{};
    std::uint16_t rows{};
    friend bool operator==(const SizeState&, const SizeState&) = default;
};

struct GetSizeStateResult {
    std::optional<std::string> self_participant{};
    SizeState state{};
    friend bool operator==(const GetSizeStateResult&, const GetSizeStateResult&) = default;
};

enum class GraphicsStatusEventKind {
    kitty_image_budget_worker_start_failed,
    kitty_image_budget_update_failed,
    cell_pixel_update_retries_exhausted,
};

struct GraphicsStatusEvent {
    std::optional<std::uint16_t> attempts{};
    std::optional<std::uint16_t> cell_height{};
    std::optional<std::uint16_t> cell_width{};
    std::optional<std::string> error{};
    GraphicsStatusEventKind kind{};
    std::optional<std::uint64_t> remaining{};
    std::optional<bool> retry_exhausted{};
    std::optional<std::string> summary{};
    friend bool operator==(const GraphicsStatusEvent&, const GraphicsStatusEvent&) = default;
};

struct GuestUrlAcknowledgeResult {
    bool accepted{};
    friend bool operator==(const GuestUrlAcknowledgeResult&, const GuestUrlAcknowledgeResult&) = default;
};

struct GuestUrlClaimResult {
    bool claimed{};
    friend bool operator==(const GuestUrlClaimResult&, const GuestUrlClaimResult&) = default;
};

struct GuestUrlOpenResult {
    bool opened{};
    friend bool operator==(const GuestUrlOpenResult&, const GuestUrlOpenResult&) = default;
};

struct GuestUrlSubscribeResult {
    bool url_open_ready{};
    friend bool operator==(const GuestUrlSubscribeResult&, const GuestUrlSubscribeResult&) = default;
};

struct HistoryChangedEvent {
    std::vector<std::string> kinds{};
    std::uint64_t revision{};
    friend bool operator==(const HistoryChangedEvent&, const HistoryChangedEvent&) = default;
};

struct HistorySearchRange {
    std::uint32_t end{};
    std::uint32_t start{};
    friend bool operator==(const HistorySearchRange&, const HistorySearchRange&) = default;
};

struct HistorySearchHit {
    std::int64_t at_ms{};
    std::vector<HistorySearchRange> highlights{};
    std::string key{};
    std::string kind{};
    std::optional<std::int64_t> position{};
    std::string snippet{};
    std::string target{};
    std::string title{};
    friend bool operator==(const HistorySearchHit&, const HistorySearchHit&) = default;
};

struct HistorySearchRequest {
    std::optional<std::vector<std::string>> kinds{};
    Field<std::uint32_t> limit{};
    std::string query{};
    friend bool operator==(const HistorySearchRequest&, const HistorySearchRequest&) = default;
};

struct HistorySearchResult {
    std::vector<HistorySearchHit> hits{};
    std::uint64_t took_us{};
    friend bool operator==(const HistorySearchResult&, const HistorySearchResult&) = default;
};

enum class HomeChiefState {
    working,
    waiting,
    idle,
};

enum class HomeInboxKind {
    chief,
    direct,
    channel,
    group,
};

struct HomeInboxRequest {
    Field<std::vector<std::string>> ids{};
    Field<std::uint64_t> limit{};
    Field<std::uint64_t> offset{};
    Field<std::vector<std::string>> owners{};
    Field<std::string> scope{};
    Field<std::uint64_t> since{};
    friend bool operator==(const HomeInboxRequest&, const HomeInboxRequest&) = default;
};

struct HomeInboxRow {
    std::string activity_at{};
    std::optional<std::string> chief{};
    std::optional<HomeChiefState> chief_state{};
    std::string id{};
    std::optional<std::uint64_t> index{};
    HomeInboxKind kind{};
    std::optional<std::string> last_author{};
    bool marked_unread{};
    bool muted{};
    std::string name{};
    std::string owner{};
    std::optional<std::uint64_t> pin_position{};
    bool pinned{};
    std::optional<std::string> preview{};
    std::uint64_t unread{};
    friend bool operator==(const HomeInboxRow&, const HomeInboxRow&) = default;
};

struct HomeInboxResult {
    std::string cloud{};
    std::optional<bool> full{};
    std::string me{};
    std::optional<std::uint64_t> offset{};
    std::optional<std::string> order{};
    std::optional<std::vector<std::string>> removed{};
    std::optional<std::uint64_t> revision{};
    std::vector<HomeInboxRow> rows{};
    std::optional<std::uint64_t> total{};
    std::optional<bool> window{};
    friend bool operator==(const HomeInboxResult&, const HomeInboxResult&) = default;
};

struct HostSizePolicyRequest {
    HostSizeMode mode{};
    Field<std::vector<std::string>> order{};
    friend bool operator==(const HostSizePolicyRequest&, const HostSizePolicyRequest&) = default;
};

enum class IdMappingKind {
    workspace,
    screen,
    pane,
    surface,
};

struct IdMapping {
    Id id{};
    IdMappingKind kind{};
    std::string short_id{};
    friend bool operator==(const IdMapping&, const IdMapping&) = default;
};

struct IdentifyRequest {
    std::optional<bool> machine_metadata{};
    std::optional<bool> restore_progress{};
    std::optional<bool> revisions{};
    friend bool operator==(const IdentifyRequest&, const IdentifyRequest&) = default;
};

struct IdentifyRestore {
    std::optional<std::uint64_t> done{};
    std::uint64_t elapsed_ms{};
    std::uint64_t last_advance_ms{};
    std::string phase{};
    std::optional<std::uint64_t> total{};
    friend bool operator==(const IdentifyRestore&, const IdentifyRestore&) = default;
};

struct MachinePlatform {
    std::string arch{};
    std::string os{};
    friend bool operator==(const MachinePlatform&, const MachinePlatform&) = default;
};

struct IdentifyResult {
    Field<std::uint32_t> api_revision{};
    Field<std::string> api_version{};
    Field<std::string> build_commit{};
    Field<std::string> build_id{};
    Field<std::uint64_t> build_time{};
    std::optional<std::vector<std::string>> capabilities{};
    Field<std::string> cli_path{};
    Field<std::string> crate_version{};
    std::string generation{};
    Field<std::string> ghostty_commit{};
    Field<std::string> install{};
    Field<std::string> launch_snapshot_path{};
    std::optional<bool> lifecycle_ready{};
    std::optional<std::vector<std::string>> machine_capabilities{};
    std::optional<std::string> machine_device{};
    std::optional<std::string> machine_id{};
    std::optional<std::string> machine_name{};
    std::optional<MachinePlatform> machine_platform{};
    std::optional<std::string> machine_symbol{};
    Field<std::uint32_t> min_api_revision{};
    Field<std::string> min_api_version{};
    std::uint32_t pid{};
    std::uint32_t protocol{};
    std::string registry_id{};
    std::optional<IdentifyRestore> restore{};
    Field<std::string> screen_device_id{};
    std::string session{};
    std::optional<std::string> session_id{};
    std::uint64_t terminal_revision{};
    Field<std::string> update_command{};
    std::string version{};
    std::uint64_t workspace_revision{};
    friend bool operator==(const IdentifyResult&, const IdentifyResult&) = default;
};

enum class IdsRequestKind {
    workspace,
    screen,
    pane,
    surface,
};

struct IdsRequest {
    Field<IdsRequestKind> kind{};
    friend bool operator==(const IdsRequest&, const IdsRequest&) = default;
};

struct IdsResult {
    std::vector<IdMapping> ids{};
    friend bool operator==(const IdsResult&, const IdsResult&) = default;
};

struct ImportBookmarksRequest {
    std::string browser_profile_id{};
    Field<std::uint64_t> index{};
    Field<std::string> mutation_id{};
    std::vector<BookmarkImportNode> nodes{};
    Field<std::string> origin{};
    std::string parent{};
    std::optional<bool> replace{};
    Field<std::string> source_key{};
    friend bool operator==(const ImportBookmarksRequest&, const ImportBookmarksRequest&) = default;
};

struct ImportBookmarksResult {
    std::uint64_t count{};
    bool replayed{};
    std::vector<std::string> root_ids{};
    Json::Object additional_properties{};
    friend bool operator==(const ImportBookmarksResult&, const ImportBookmarksResult&) = default;
};

struct ImportSessionOrganizationRequest {
    std::optional<std::vector<JsonValue>> groups{};
    std::string session_id{};
    std::optional<std::vector<JsonValue>> workspaces{};
    friend bool operator==(const ImportSessionOrganizationRequest&, const ImportSessionOrganizationRequest&) = default;
};

struct JournalFrontendEventRequest {
    FrontendJournalEvent event{};
    friend bool operator==(const JournalFrontendEventRequest&, const JournalFrontendEventRequest&) = default;
};

struct JournalFrontendEventResult {
    friend bool operator==(const JournalFrontendEventResult&, const JournalFrontendEventResult&) = default;
};

enum class KeybindingsChangedEventOrigin {
    user,
    cli,
    mcp,
    script,
    remote,
    app,
    file,
};

struct KeybindingsChangedEvent {
    KeybindingsChangedEventOrigin origin{};
    std::uint64_t revision{};
    friend bool operator==(const KeybindingsChangedEvent&, const KeybindingsChangedEvent&) = default;
};

struct KittyGraphicsState {
    std::uint32_t alternate_next_image_id{};
    std::uint32_t alternate_replay_next_image_id{};
    std::uint64_t image_bytes{};
    std::uint64_t images{};
    std::uint64_t inflight_bytes{};
    std::uint64_t placements{};
    std::uint32_t primary_next_image_id{};
    std::uint32_t primary_replay_next_image_id{};
    std::uint32_t replay_cursor_offset{};
    friend bool operator==(const KittyGraphicsState&, const KittyGraphicsState&) = default;
};

struct KittyImageAlias {
    std::uint32_t image_id{};
    std::uint32_t image_number{};
    friend bool operator==(const KittyImageAlias&, const KittyImageAlias&) = default;
};

struct LayoutChangedEvent {
    std::optional<Id> active_pane{};
    std::optional<Layout> layout{};
    std::optional<std::uint64_t> layout_revision{};
    Id screen{};
    std::optional<std::string> transaction{};
    std::optional<Id> workspace{};
    Field<Id> zoomed_pane{};
    friend bool operator==(const LayoutChangedEvent&, const LayoutChangedEvent&) = default;
};

struct LayoutRowNode {
    std::uint64_t height{};
    Id id{};
    Layout layout{};
    friend bool operator==(const LayoutRowNode&, const LayoutRowNode&) = default;
};

struct LayoutColumnNode {
    std::optional<ColumnDock> dock{};
    Id id{};
    Layout layout{};
    std::optional<std::vector<LayoutRowNode>> rows{};
    double width{};
    friend bool operator==(const LayoutColumnNode&, const LayoutColumnNode&) = default;
};

struct LayoutSizePaneWidth {
    Id pane{};
    float width{};
    friend bool operator==(const LayoutSizePaneWidth&, const LayoutSizePaneWidth&) = default;
};

struct LayoutSizeSplitRatio {
    float ratio{};
    Id split{};
    friend bool operator==(const LayoutSizeSplitRatio&, const LayoutSizeSplitRatio&) = default;
};

struct LayoutSizeValue {
    using Variant = std::variant<LayoutSizeSplitRatio, LayoutSizePaneWidth>;
    Variant value{};
    friend bool operator==(const LayoutSizeValue&, const LayoutSizeValue&) = default;
};

struct LayoutUndoConfirmationRequired {
    std::vector<Id> closes_panes{};
    std::uint64_t revision{};
    Id screen{};
    friend bool operator==(const LayoutUndoConfirmationRequired&, const LayoutUndoConfirmationRequired&) = default;
};

struct LayoutUndoUndone {
    std::optional<bool> confirmation_required{};
    std::uint64_t revision{};
    Id screen{};
    friend bool operator==(const LayoutUndoUndone&, const LayoutUndoUndone&) = default;
};

struct LayoutUndoResult {
    using Variant = std::variant<LayoutUndoUndone, LayoutUndoConfirmationRequired>;
    Variant value{};
    friend bool operator==(const LayoutUndoResult&, const LayoutUndoResult&) = default;
};

struct ListAgentsRequest {
    Field<AgentState> state{};
    Field<Id> surface{};
    friend bool operator==(const ListAgentsRequest&, const ListAgentsRequest&) = default;
};

struct ListAgentsResult {
    std::vector<AgentRecord> agents{};
    friend bool operator==(const ListAgentsResult&, const ListAgentsResult&) = default;
};

struct ListBookmarksRequest {
    std::string browser_profile_id{};
    friend bool operator==(const ListBookmarksRequest&, const ListBookmarksRequest&) = default;
};

struct ListBookmarksResult {
    std::vector<Bookmark> bookmarks{};
    std::uint64_t bookmarks_revision{};
    Json::Object additional_properties{};
    friend bool operator==(const ListBookmarksResult&, const ListBookmarksResult&) = default;
};

struct ListClientsRequest {
    friend bool operator==(const ListClientsRequest&, const ListClientsRequest&) = default;
};

struct ListClientsResult {
    std::vector<ClientInfo> value{};
    friend bool operator==(const ListClientsResult&, const ListClientsResult&) = default;
};

struct ListNotificationsRequest {
    Field<std::uint64_t> limit{};
    std::optional<bool> stats{};
    friend bool operator==(const ListNotificationsRequest&, const ListNotificationsRequest&) = default;
};

struct ListPersonalKnown {
    Field<std::uint64_t> personal_revision{};
    Field<std::string> registry_id{};
    friend bool operator==(const ListPersonalKnown&, const ListPersonalKnown&) = default;
};

struct ListPersonalRequest {
    Field<ListPersonalKnown> known{};
    friend bool operator==(const ListPersonalRequest&, const ListPersonalRequest&) = default;
};

struct ListSavedScreenGroupsRequest {
    friend bool operator==(const ListSavedScreenGroupsRequest&, const ListSavedScreenGroupsRequest&) = default;
};

struct ListSavedTabGroupsRequest {
    friend bool operator==(const ListSavedTabGroupsRequest&, const ListSavedTabGroupsRequest&) = default;
};

struct SavedTabGroupMember {
    Field<std::string> cwd{};
    Field<std::string> engine{};
    std::string kind{};
    Field<std::string> profile_id{};
    Field<std::string> terminal_id{};
    Field<std::string> title{};
    std::optional<std::string> url{};
    Json::Object additional_properties{};
    friend bool operator==(const SavedTabGroupMember&, const SavedTabGroupMember&) = default;
};

struct SavedTabGroupRecord {
    std::string color{};
    std::string id{};
    std::vector<SavedTabGroupMember> members{};
    std::string name{};
    std::string room{};
    std::uint64_t updated_at_ms{};
    Json::Object additional_properties{};
    friend bool operator==(const SavedTabGroupRecord&, const SavedTabGroupRecord&) = default;
};

struct ListSavedTabGroupsResult {
    std::vector<SavedTabGroupRecord> saved_groups{};
    Json::Object additional_properties{};
    friend bool operator==(const ListSavedTabGroupsResult&, const ListSavedTabGroupsResult&) = default;
};

struct ListTabGroupsRequest {
    friend bool operator==(const ListTabGroupsRequest&, const ListTabGroupsRequest&) = default;
};

struct TabGroupRun {
    bool collapsed{};
    std::string color{};
    std::uint64_t count{};
    Field<std::string> icon{};
    std::string id{};
    std::string name{};
    std::optional<Id> pane{};
    std::optional<std::string> saved_id{};
    std::uint64_t start{};
    std::vector<Id> surfaces{};
    Json::Object additional_properties{};
    friend bool operator==(const TabGroupRun&, const TabGroupRun&) = default;
};

struct ListTabGroupsResult {
    std::vector<TabGroupRun> groups{};
    Json::Object additional_properties{};
    friend bool operator==(const ListTabGroupsResult&, const ListTabGroupsResult&) = default;
};

struct ListTerminalCommandsRequest {
    Field<std::string> after_id{};
    Field<std::uint32_t> limit{};
    friend bool operator==(const ListTerminalCommandsRequest&, const ListTerminalCommandsRequest&) = default;
};

struct ListTerminalsRequest {
    friend bool operator==(const ListTerminalsRequest&, const ListTerminalsRequest&) = default;
};

struct TerminalExitOutcomeExit {
    std::int32_t code{};
    friend bool operator==(const TerminalExitOutcomeExit&, const TerminalExitOutcomeExit&) = default;
};

struct TerminalExitOutcomeSignal {
    bool core_dumped{};
    std::int32_t signal{};
    friend bool operator==(const TerminalExitOutcomeSignal&, const TerminalExitOutcomeSignal&) = default;
};

struct TerminalExitOutcomeUnknown {
    std::string reason{};
    friend bool operator==(const TerminalExitOutcomeUnknown&, const TerminalExitOutcomeUnknown&) = default;
};

struct TerminalExitOutcome {
    using Variant = std::variant<TerminalExitOutcomeExit, TerminalExitOutcomeSignal, TerminalExitOutcomeUnknown>;
    Variant value{};
    friend bool operator==(const TerminalExitOutcome&, const TerminalExitOutcome&) = default;
};

struct TerminalExit {
    std::uint64_t exited_at_ms{};
    TerminalExitOutcome outcome{};
    friend bool operator==(const TerminalExit&, const TerminalExit&) = default;
};

enum class TerminalLifecycle {
    launching,
    adopting,
    running,
    exited,
    tombstoned,
};

struct TerminalRecord {
    std::optional<TerminalExit> exit{};
    JsonValue launch_spec{};
    TerminalLifecycle lifecycle{};
    std::string terminal_id{};
    std::optional<std::string> terminal_incarnation{};
    std::string workspace_key{};
    friend bool operator==(const TerminalRecord&, const TerminalRecord&) = default;
};

struct ListTerminalsResult {
    std::string generation{};
    std::string registry_id{};
    std::uint64_t terminal_revision{};
    std::vector<TerminalRecord> terminals{};
    friend bool operator==(const ListTerminalsResult&, const ListTerminalsResult&) = default;
};

struct ListWorkspaceGroupsRequest {
    friend bool operator==(const ListWorkspaceGroupsRequest&, const ListWorkspaceGroupsRequest&) = default;
};

struct ListWorkspacesHave {
    std::string digests{};
    std::vector<Id> ids{};
    friend bool operator==(const ListWorkspacesHave&, const ListWorkspacesHave&) = default;
};

struct ListWorkspacesKnown {
    Field<std::string> generation{};
    Field<std::uint64_t> pane_revision{};
    Field<std::string> registry_id{};
    Field<std::uint64_t> terminal_revision{};
    Field<std::string> tree_revision{};
    Field<std::uint64_t> workspace_revision{};
    friend bool operator==(const ListWorkspacesKnown&, const ListWorkspacesKnown&) = default;
};

struct ListWorkspacesSince {
    std::string epoch{};
    std::uint64_t seq{};
    friend bool operator==(const ListWorkspacesSince&, const ListWorkspacesSince&) = default;
};

struct ListWorkspacesSnapshot {
    Json value{};
    friend bool operator==(const ListWorkspacesSnapshot&, const ListWorkspacesSnapshot&) = default;
};

struct ListWorkspacesRequest {
    Field<std::uint64_t> after{};
    Field<ListWorkspacesHave> have{};
    Field<ListWorkspacesKnown> known{};
    Field<std::uint64_t> limit{};
    Field<ListWorkspacesSince> since{};
    Field<ListWorkspacesSnapshot> snapshot{};
    friend bool operator==(const ListWorkspacesRequest&, const ListWorkspacesRequest&) = default;
};

struct LiveAutoRequest {
    std::string op{};
    Field<std::string> worktree{};
    friend bool operator==(const LiveAutoRequest&, const LiveAutoRequest&) = default;
};

enum class NotificationLevel {
    info,
    warning,
    error,
};

enum class NotificationSource {
    cli,
    terminal,
    agent,
    daemon,
};

struct NotificationMarker {
    NotificationLevel level{};
    Id notification{};
    std::optional<NotificationSource> source{};
    bool unread{};
    friend bool operator==(const NotificationMarker&, const NotificationMarker&) = default;
};

enum class ProgramStatusState {
    working,
    blocked,
    error,
    done,
};

struct ShownProgramStatus {
    std::optional<std::uint16_t> progress{};
    ProgramStatusState state{};
    friend bool operator==(const ShownProgramStatus&, const ShownProgramStatus&) = default;
};

struct TabAttention {
    std::uint64_t at_ms{};
    std::string reason{};
    friend bool operator==(const TabAttention&, const TabAttention&) = default;
};

enum class TabBrowserRenderer {
    daemon,
    frontend,
};

enum class TabBrowserSource {
    external,
    launched,
};

enum class TabBrowserStatus {
    starting,
    live,
    failed,
};

enum class TabKind {
    pty,
    browser,
    conversation,
    remote_terminal,
};

struct Tab {
    std::optional<JsonValue> app{};
    Field<TabAttention> attention{};
    Field<std::string> browser_engine{};
    Field<std::string> browser_error{};
    Field<bool> browser_frames_stalled{};
    Field<std::string> browser_owner{};
    Field<std::string> browser_profile_id{};
    Field<TabBrowserRenderer> browser_renderer{};
    std::optional<TabBrowserSource> browser_source{};
    Field<TabBrowserStatus> browser_status{};
    Field<std::string> content_resource_id{};
    Field<ConversationTabRecord> conversation{};
    Field<std::string> cwd{};
    bool dead{};
    Field<JsonValue> end{};
    Field<std::string> favicon_url{};
    Field<std::string> git_branch{};
    std::optional<bool> git_detached{};
    Field<std::string> group{};
    Field<std::uint64_t> host_record_version{};
    TabKind kind{};
    std::optional<std::string> name{};
    Field<NotificationMarker> notification{};
    std::optional<bool> pinned{};
    Field<std::string> pinned_url{};
    Field<ShownProgramStatus> program_status{};
    Field<JsonValue> relaunch{};
    std::optional<JsonValue> remote{};
    std::optional<std::string> short_id{};
    std::optional<Size> size{};
    std::optional<bool> supports_clear_history_key_fallback{};
    Id surface{};
    Field<std::string> tab_resource_id{};
    Field<std::string> terminal_host_fallback{};
    Field<std::string> terminal_id{};
    Field<std::string> terminal_incarnation{};
    Field<std::string> terminal_resource_id{};
    Field<std::string> terminal_state{};
    std::string title{};
    Field<std::string> title_activity{};
    std::optional<std::string> title_text{};
    Field<std::string> url{};
    friend bool operator==(const Tab&, const Tab&) = default;
};

struct LivePane {
    std::uint64_t active_tab{};
    std::optional<std::uint64_t> focused_at{};
    Id id{};
    std::optional<std::string> name{};
    Field<std::string> resource_id{};
    std::optional<std::string> short_id{};
    std::optional<std::vector<TabGroupRun>> tab_groups{};
    std::vector<Tab> tabs{};
    friend bool operator==(const LivePane&, const LivePane&) = default;
};

struct MachineListeningTcpRequest {
    friend bool operator==(const MachineListeningTcpRequest&, const MachineListeningTcpRequest&) = default;
};

struct MachineListeningTcpResult {
    std::string stdout{};
    friend bool operator==(const MachineListeningTcpResult&, const MachineListeningTcpResult&) = default;
};

struct MachineUsage {
    double api_equivalent_usd{};
    std::optional<std::string> as_of{};
    std::uint32_t period_days{};
    std::uint64_t total_tokens{};
    std::string vm_id{};
    friend bool operator==(const MachineUsage&, const MachineUsage&) = default;
};

struct MachineUsageChangedEvent {
    std::optional<MachineUsage> usage{};
    friend bool operator==(const MachineUsageChangedEvent&, const MachineUsageChangedEvent&) = default;
};

struct MachineUsageRequest {
    friend bool operator==(const MachineUsageRequest&, const MachineUsageRequest&) = default;
};

struct MachineUsageResult {
    std::optional<MachineUsage> usage{};
    friend bool operator==(const MachineUsageResult&, const MachineUsageResult&) = default;
};

struct MarkWorkspacesProviderManagedRequest {
    std::string authority{};
    friend bool operator==(const MarkWorkspacesProviderManagedRequest&, const MarkWorkspacesProviderManagedRequest&) = default;
};

struct MintTerminalRendererByTerminalRequest {
    std::string terminal{};
    std::optional<std::uint64_t> ttl_ms{};
    friend bool operator==(const MintTerminalRendererByTerminalRequest&, const MintTerminalRendererByTerminalRequest&) = default;
};

struct MintTerminalRendererRequest {
    Id surface{};
    std::optional<std::uint64_t> ttl_ms{};
    friend bool operator==(const MintTerminalRendererRequest&, const MintTerminalRendererRequest&) = default;
};

struct MintTerminalRendererResult {
    std::string endpoint{};
    std::string incarnation{};
    std::uint16_t protocol_version{};
    std::uint32_t rights{};
    std::optional<bool> supports_viewer_size_priority{};
    std::string terminal_id{};
    std::string token{};
    std::uint64_t ttl_ms{};
    friend bool operator==(const MintTerminalRendererResult&, const MintTerminalRendererResult&) = default;
};

struct MoveBookmarkRequest {
    std::string bookmark{};
    std::uint64_t index{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    std::string parent{};
    friend bool operator==(const MoveBookmarkRequest&, const MoveBookmarkRequest&) = default;
};

struct MoveBrowserProfileRequest {
    std::string browser_profile{};
    std::uint64_t index{};
    friend bool operator==(const MoveBrowserProfileRequest&, const MoveBrowserProfileRequest&) = default;
};

struct MoveColumnRequest {
    ColumnMoveDirection direction{};
    Id pane{};
    friend bool operator==(const MoveColumnRequest&, const MoveColumnRequest&) = default;
};

struct MovePersonalGroupRequest {
    std::string group{};
    std::uint64_t index{};
    friend bool operator==(const MovePersonalGroupRequest&, const MovePersonalGroupRequest&) = default;
};

struct MoveProfileRequest {
    std::uint64_t index{};
    std::string profile{};
    friend bool operator==(const MoveProfileRequest&, const MoveProfileRequest&) = default;
};

struct MoveScreenGroupRequest {
    std::string group{};
    Field<std::uint64_t> index{};
    std::optional<bool> new_workspace{};
    Field<Id> workspace{};
    friend bool operator==(const MoveScreenGroupRequest&, const MoveScreenGroupRequest&) = default;
};

struct MoveScreenRequest {
    Field<std::uint64_t> index{};
    std::optional<bool> new_workspace{};
    Id screen{};
    Field<Id> workspace{};
    friend bool operator==(const MoveScreenRequest&, const MoveScreenRequest&) = default;
};

struct PaneRef {
    Json value{};
    friend bool operator==(const PaneRef&, const PaneRef&) = default;
};

struct MoveTabGroupRequest {
    std::string group{};
    Field<std::uint64_t> index{};
    Field<PaneRef> pane{};
    Field<std::string> transaction{};
    friend bool operator==(const MoveTabGroupRequest&, const MoveTabGroupRequest&) = default;
};

struct MoveTabGroupToColumnRequest {
    Field<Id> after_column{};
    std::string group{};
    Field<PaneRef> pane{};
    Field<Id> screen{};
    Field<std::string> transaction{};
    Field<float> width{};
    friend bool operator==(const MoveTabGroupToColumnRequest&, const MoveTabGroupToColumnRequest&) = default;
};

struct MoveTabGroupToNewWorkspaceRequest {
    std::string group{};
    Field<std::uint64_t> index{};
    Field<std::string> transaction{};
    Field<std::string> workspace_group{};
    friend bool operator==(const MoveTabGroupToNewWorkspaceRequest&, const MoveTabGroupToNewWorkspaceRequest&) = default;
};

struct MoveTabGroupToSplitRequest {
    std::string edge{};
    std::string group{};
    PaneRef pane{};
    Field<float> ratio{};
    Field<SplitSizingPolicy> sizing{};
    Field<std::string> transaction{};
    friend bool operator==(const MoveTabGroupToSplitRequest&, const MoveTabGroupToSplitRequest&) = default;
};

struct MoveTabRequest {
    std::uint64_t index{};
    Id pane{};
    Id surface{};
    Field<std::string> transaction{};
    friend bool operator==(const MoveTabRequest&, const MoveTabRequest&) = default;
};

struct SplitRespawn {
    Field<std::string> cwd{};
    Field<std::string> engine{};
    Field<std::map<std::string, std::string, std::less<>>> env{};
    std::string kind{};
    Field<std::string> profile_id{};
    Field<std::vector<std::string>> shell_args{};
    Field<std::string> terminal_id{};
    Field<std::string> url{};
    friend bool operator==(const SplitRespawn&, const SplitRespawn&) = default;
};

struct MoveTabToColumnRequest {
    Field<Id> after_column{};
    Field<ColumnPin> dock{};
    std::optional<bool> keep_focus{};
    Field<Id> pane{};
    Field<std::string> pane_id{};
    Field<SplitRespawn> respawn{};
    Field<Id> screen{};
    Id surface{};
    Field<std::string> transaction{};
    Field<float> width{};
    friend bool operator==(const MoveTabToColumnRequest&, const MoveTabToColumnRequest&) = default;
};

struct MoveTabToNewWorkspaceRequest {
    Field<std::string> group{};
    Field<std::uint64_t> index{};
    Field<std::string> name{};
    Id surface{};
    Field<std::string> transaction{};
    friend bool operator==(const MoveTabToNewWorkspaceRequest&, const MoveTabToNewWorkspaceRequest&) = default;
};

struct MoveTabToSplitRequest {
    std::string edge{};
    std::optional<bool> keep_focus{};
    Id pane{};
    Field<std::string> pane_id{};
    Field<float> ratio{};
    Field<SplitRespawn> respawn{};
    Field<SplitSizingPolicy> sizing{};
    Id surface{};
    Field<std::string> transaction{};
    friend bool operator==(const MoveTabToSplitRequest&, const MoveTabToSplitRequest&) = default;
};

struct MoveTabToWorkspaceRequest {
    Id surface{};
    Field<std::string> transaction{};
    Field<Id> workspace{};
    friend bool operator==(const MoveTabToWorkspaceRequest&, const MoveTabToWorkspaceRequest&) = default;
};

struct MoveTerminalRequest {
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_revision{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    std::string terminal_id{};
    Field<std::string> terminal_incarnation{};
    std::string workspace_key{};
    friend bool operator==(const MoveTerminalRequest&, const MoveTerminalRequest&) = default;
};

struct MoveTerminalResult {
    bool changed{};
    std::string generation{};
    TerminalLifecycle lifecycle{};
    std::optional<Id> pane{};
    std::optional<std::string> pane_id{};
    std::string registry_id{};
    bool replayed{};
    std::optional<Id> screen{};
    std::optional<std::string> screen_id{};
    std::optional<Id> surface{};
    std::optional<std::string> tab_id{};
    std::string terminal_id{};
    std::optional<std::string> terminal_incarnation{};
    std::optional<std::string> terminal_resource_id{};
    std::uint64_t terminal_revision{};
    std::optional<Id> workspace{};
    std::optional<std::string> workspace_id{};
    std::string workspace_key{};
    friend bool operator==(const MoveTerminalResult&, const MoveTerminalResult&) = default;
};

struct MoveWorkspaceGroupRequest {
    std::string group{};
    std::uint64_t index{};
    friend bool operator==(const MoveWorkspaceGroupRequest&, const MoveWorkspaceGroupRequest&) = default;
};

struct MoveWorkspaceRequest {
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_revision{};
    std::uint64_t index{};
    Field<std::string> key{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    Field<Id> workspace{};
    friend bool operator==(const MoveWorkspaceRequest&, const MoveWorkspaceRequest&) = default;
};

struct MoveWorkspaceToGroupRequest {
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_revision{};
    Field<std::string> group{};
    Field<std::uint64_t> index{};
    Field<std::string> key{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    Field<Id> workspace{};
    friend bool operator==(const MoveWorkspaceToGroupRequest&, const MoveWorkspaceToGroupRequest&) = default;
};

struct NewBrowserTabRequest {
    Field<std::uint16_t> cols{};
    Field<Id> pane{};
    Field<std::uint16_t> rows{};
    std::string url{};
    friend bool operator==(const NewBrowserTabRequest&, const NewBrowserTabRequest&) = default;
};

struct TabPlace {
    Field<Id> after{};
    Field<std::string> after_creation{};
    Field<Id> before{};
    Field<bool> joins{};
    Field<bool> start{};
    friend bool operator==(const TabPlace&, const TabPlace&) = default;
};

struct NewConversationTabRequest {
    Field<AgentSessionSource> agent_session{};
    Field<std::uint16_t> cols{};
    Field<std::string> conversation{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    Field<std::string> owner{};
    Field<std::string> page{};
    Field<Id> pane{};
    Field<TabPlace> place{};
    Field<std::string> route{};
    Field<std::uint16_t> rows{};
    Field<ConversationTabSplit> split{};
    Field<std::string> transaction{};
    Field<Id> workspace{};
    friend bool operator==(const NewConversationTabRequest&, const NewConversationTabRequest&) = default;
};

struct NewConversationTabResult {
    std::optional<std::string> content_resource_id{};
    ConversationTabRecord conversation{};
    bool replayed{};
    Id surface{};
    std::optional<std::string> tab_resource_id{};
    std::optional<std::string> transaction{};
    friend bool operator==(const NewConversationTabResult&, const NewConversationTabResult&) = default;
};

struct NewFrontendBrowserTabRequest {
    std::optional<bool> activate{};
    Field<Id> after{};
    Field<std::uint16_t> cols{};
    std::string engine{};
    Field<std::string> favicon_url{};
    Field<std::string> idempotency_key{};
    Field<std::string> owner{};
    Field<Id> pane{};
    Field<TabPlace> place{};
    Field<std::string> profile_id{};
    Field<std::uint16_t> rows{};
    Field<ConversationTabSplit> split{};
    Field<std::string> title{};
    Field<std::string> transaction{};
    std::string url{};
    Field<Id> workspace{};
    friend bool operator==(const NewFrontendBrowserTabRequest&, const NewFrontendBrowserTabRequest&) = default;
};

struct NewPaneRequest {
    Field<std::uint16_t> cols{};
    Field<std::string> cwd{};
    Field<std::map<std::string, std::string, std::less<>>> env{};
    std::optional<bool> keep{};
    Id pane{};
    Field<std::string> pane_id{};
    Field<std::uint16_t> rows{};
    Field<std::vector<std::string>> shell_args{};
    Field<std::string> tab_id{};
    Field<std::string> terminal_id{};
    friend bool operator==(const NewPaneRequest&, const NewPaneRequest&) = default;
};

enum class PaneKind {
    pty,
    browser,
};

struct NewPaneRightRequest {
    Field<std::uint16_t> cols{};
    Field<std::string> cwd{};
    Field<std::map<std::string, std::string, std::less<>>> env{};
    std::optional<bool> keep{};
    Field<PaneKind> kind{};
    Id pane{};
    Field<std::string> pane_id{};
    Field<std::uint16_t> rows{};
    Field<std::vector<std::string>> shell_args{};
    Field<ColumnSide> side{};
    Field<std::string> tab_id{};
    Field<std::string> terminal_id{};
    Field<std::string> url{};
    Field<float> width{};
    friend bool operator==(const NewPaneRightRequest&, const NewPaneRightRequest&) = default;
};

struct NewRemoteTerminalTabRequest {
    Field<std::uint16_t> cols{};
    Field<Id> pane{};
    Field<std::uint16_t> rows{};
    std::string session_id{};
    std::string session_name{};
    std::string terminal_id{};
    Field<std::string> title{};
    friend bool operator==(const NewRemoteTerminalTabRequest&, const NewRemoteTerminalTabRequest&) = default;
};

struct NewRowRequest {
    Field<std::uint16_t> cols{};
    Field<std::string> cwd{};
    Field<std::map<std::string, std::string, std::less<>>> env{};
    std::uint64_t height_permille{};
    std::optional<bool> keep{};
    Id pane{};
    Field<std::string> pane_id{};
    Field<std::uint16_t> rows{};
    Field<std::vector<std::string>> shell_args{};
    Field<std::string> tab_id{};
    Field<std::string> terminal_id{};
    Field<std::string> transaction{};
    friend bool operator==(const NewRowRequest&, const NewRowRequest&) = default;
};

struct NewRowResult {
    Id pane{};
    std::optional<std::string> pane_id{};
    std::optional<std::string> screen_id{};
    Id surface{};
    std::optional<std::string> tab_id{};
    Field<std::string> terminal_id{};
    Field<std::string> terminal_incarnation{};
    std::optional<std::string> terminal_resource_id{};
    std::optional<std::string> transaction{};
    std::optional<std::string> workspace_id{};
    friend bool operator==(const NewRowResult&, const NewRowResult&) = default;
};

struct NewScreenRequest {
    Field<std::string> color{};
    Field<std::uint16_t> cols{};
    Field<std::string> cwd{};
    Field<std::map<std::string, std::string, std::less<>>> env{};
    Field<std::string> group{};
    Field<std::string> icon{};
    Field<std::uint64_t> index{};
    Field<bool> pinned{};
    Field<std::uint16_t> rows{};
    Field<std::string> screen_name{};
    Field<std::vector<std::string>> shell_args{};
    Field<std::string> terminal_id{};
    Field<Id> workspace{};
    friend bool operator==(const NewScreenRequest&, const NewScreenRequest&) = default;
};

struct NewTabRequest {
    Field<std::uint16_t> cols{};
    Field<std::string> cwd{};
    Field<std::map<std::string, std::string, std::less<>>> env{};
    std::optional<bool> keep{};
    Field<Id> pane{};
    Field<TabPlace> place{};
    Field<std::uint16_t> rows{};
    Field<std::vector<std::string>> shell_args{};
    Field<std::string> terminal_id{};
    Field<std::string> transaction{};
    friend bool operator==(const NewTabRequest&, const NewTabRequest&) = default;
};

struct NewWorkspaceRequest {
    Field<std::uint16_t> cols{};
    Field<std::string> name{};
    Field<std::uint16_t> rows{};
    friend bool operator==(const NewWorkspaceRequest&, const NewWorkspaceRequest&) = default;
};

struct NoteSizeActivityRequest {
    Id surface{};
    Field<std::string> view{};
    friend bool operator==(const NoteSizeActivityRequest&, const NoteSizeActivityRequest&) = default;
};

struct NoteSizeActivityResult {
    bool changed{};
    std::string participant{};
    friend bool operator==(const NoteSizeActivityResult&, const NoteSizeActivityResult&) = default;
};

struct NotificationEvent {
    std::string body{};
    std::optional<bool> desktop{};
    NotificationLevel level{};
    Id notification{};
    std::optional<bool> reply{};
    std::optional<NotificationSource> source{};
    std::optional<Id> surface{};
    std::string title{};
    friend bool operator==(const NotificationEvent&, const NotificationEvent&) = default;
};

struct NotifyRequest {
    std::string body{};
    Field<NotificationLevel> level{};
    Field<NotificationSource> source{};
    Field<Id> surface{};
    std::string title{};
    friend bool operator==(const NotifyRequest&, const NotifyRequest&) = default;
};

struct NotifyResult {
    Id notification{};
    friend bool operator==(const NotifyResult&, const NotifyResult&) = default;
};

struct OfferLinkToPhoneRequest {
    std::string terminal_id{};
    std::string url{};
    friend bool operator==(const OfferLinkToPhoneRequest&, const OfferLinkToPhoneRequest&) = default;
};

struct TerminalColors {
    std::optional<ColorHex> bg{};
    Field<ColorHex> cursor{};
    Field<bool> cursor_blink{};
    Field<CursorStyle> cursor_style{};
    std::optional<ColorHex> fg{};
    std::optional<TerminalColorOverrides> overrides{};
    std::optional<std::map<std::string, ColorHex, std::less<>>> palette{};
    std::optional<ColorHex> selection_bg{};
    std::optional<ColorHex> selection_fg{};
    friend bool operator==(const TerminalColors&, const TerminalColors&) = default;
};

struct OutputEvent {
    std::optional<TerminalColors> colors{};
    Base64 data{};
    Id surface{};
    friend bool operator==(const OutputEvent&, const OutputEvent&) = default;
};

struct OverflowEvent {
    std::string error{};
    std::optional<std::string> scope{};
    std::optional<Id> surface{};
    friend bool operator==(const OverflowEvent&, const OverflowEvent&) = default;
};

struct PageCredentialRequest {
    Field<std::string> page{};
    friend bool operator==(const PageCredentialRequest&, const PageCredentialRequest&) = default;
};

struct PairingRequestedEvent {
    std::string code{};
    std::uint64_t expires_in{};
    std::string peer{};
    std::uint64_t request{};
    friend bool operator==(const PairingRequestedEvent&, const PairingRequestedEvent&) = default;
};

struct PairingResolvedEvent {
    std::uint64_t request{};
    friend bool operator==(const PairingResolvedEvent&, const PairingResolvedEvent&) = default;
};

struct PairingResponseRequest {
    bool approve{};
    std::uint64_t request{};
    friend bool operator==(const PairingResponseRequest&, const PairingResponseRequest&) = default;
};

struct Pane {
    using Variant = std::variant<LivePane, DeadPane>;
    Variant value{};
    friend bool operator==(const Pane&, const Pane&) = default;
};

struct PaneAddedEvent {
    Pane entity{};
    std::uint64_t index{};
    Id pane{};
    Id screen{};
    Id workspace{};
    friend bool operator==(const PaneAddedEvent&, const PaneAddedEvent&) = default;
};

struct PaneClosedEvent {
    Pane entity{};
    std::uint64_t index{};
    Id pane{};
    Id screen{};
    Id workspace{};
    friend bool operator==(const PaneClosedEvent&, const PaneClosedEvent&) = default;
};

struct PaneNeighborRequest {
    PaneDirection dir{};
    Id pane{};
    friend bool operator==(const PaneNeighborRequest&, const PaneNeighborRequest&) = default;
};

struct PaneNeighborResult {
    std::optional<Id> pane{};
    friend bool operator==(const PaneNeighborResult&, const PaneNeighborResult&) = default;
};

struct PaneSurfaceResult {
    Field<std::string> pane_id{};
    Field<bool> replayed{};
    std::optional<std::string> screen_id{};
    Id surface{};
    Field<std::string> tab_id{};
    Field<std::string> terminal_id{};
    Field<std::string> terminal_incarnation{};
    std::optional<std::string> terminal_resource_id{};
    std::optional<std::string> workspace_id{};
    friend bool operator==(const PaneSurfaceResult&, const PaneSurfaceResult&) = default;
};

struct ParkTabsRequest {
    std::vector<TabRef> surfaces{};
    friend bool operator==(const ParkTabsRequest&, const ParkTabsRequest&) = default;
};

struct ParticipantAvatarChangedEvent {
    std::optional<JsonValue> avatar{};
    std::string participant{};
    friend bool operator==(const ParticipantAvatarChangedEvent&, const ParticipantAvatarChangedEvent&) = default;
};

struct PasteImageRequest {
    Field<std::string> data{};
    Field<std::string> filename{};
    std::string lease{};
    Field<std::string> mime{};
    Field<std::uint64_t> offset{};
    std::string op{};
    Field<std::uint64_t> size{};
    Id surface{};
    std::string terminal_id{};
    std::string upload_id{};
    friend bool operator==(const PasteImageRequest&, const PasteImageRequest&) = default;
};

struct PasteImageResult {
    bool accepted{};
    friend bool operator==(const PasteImageResult&, const PasteImageResult&) = default;
};

struct PersonalChangedEvent {
    std::uint64_t personal_revision{};
    std::optional<JsonValue> pins{};
    std::optional<std::uint64_t> previous_revision{};
    std::optional<JsonValue> workspaces{};
    friend bool operator==(const PersonalChangedEvent&, const PersonalChangedEvent&) = default;
};

struct PhoneLinkOfferResult {
    bool offered{};
    friend bool operator==(const PhoneLinkOfferResult&, const PhoneLinkOfferResult&) = default;
};

struct PhoneOpenLinkEvent {
    std::string terminal_id{};
    std::string url{};
    friend bool operator==(const PhoneOpenLinkEvent&, const PhoneOpenLinkEvent&) = default;
};

struct PinWorkspaceRequest {
    std::string profile{};
    std::string session_id{};
    std::string workspace_key{};
    friend bool operator==(const PinWorkspaceRequest&, const PinWorkspaceRequest&) = default;
};

struct PingRequest {
    friend bool operator==(const PingRequest&, const PingRequest&) = default;
};

struct PingResult {
    Field<std::string> build_commit{};
    Field<std::string> ghostty_commit{};
    std::uint32_t protocol{};
    std::string version{};
    friend bool operator==(const PingResult&, const PingResult&) = default;
};

struct ProcessCensusRequest {
    friend bool operator==(const ProcessCensusRequest&, const ProcessCensusRequest&) = default;
};

struct ProcessInfoRequest {
    Id surface{};
    friend bool operator==(const ProcessInfoRequest&, const ProcessInfoRequest&) = default;
};

struct ProcessInfoResult {
    std::optional<std::string> command{};
    std::optional<std::string> cwd{};
    Field<std::string> foreground_cwd{};
    Field<std::string> foreground_executable{};
    std::optional<std::uint32_t> pid{};
    friend bool operator==(const ProcessInfoResult&, const ProcessInfoResult&) = default;
};

struct ProgramResumeRecord {
    std::uint64_t accepted_at_ms{};
    std::vector<std::string> argv{};
    std::optional<std::string> cwd{};
    bool cwd_from_key{};
    std::optional<std::uint64_t> exited_at_ms{};
    std::uint32_t owner_pid{};
    std::string state{};
    std::string terminal_id{};
    friend bool operator==(const ProgramResumeRecord&, const ProgramResumeRecord&) = default;
};

struct ProgramResumeRecordsRequest {
    Field<std::string> terminal_id{};
    friend bool operator==(const ProgramResumeRecordsRequest&, const ProgramResumeRecordsRequest&) = default;
};

struct ProgramResumeRecordsResult {
    std::vector<ProgramResumeRecord> records{};
    friend bool operator==(const ProgramResumeRecordsResult&, const ProgramResumeRecordsResult&) = default;
};

struct ProgramStatusChangedEvent {
    std::optional<ShownProgramStatus> program_status{};
    Id surface{};
    friend bool operator==(const ProgramStatusChangedEvent&, const ProgramStatusChangedEvent&) = default;
};

struct ProviderWorkspaceMutationResult {
    std::string key{};
    Id workspace{};
    std::uint64_t workspace_revision{};
    friend bool operator==(const ProviderWorkspaceMutationResult&, const ProviderWorkspaceMutationResult&) = default;
};

struct PutBlobRequest {
    std::string data{};
    std::string media_type{};
    friend bool operator==(const PutBlobRequest&, const PutBlobRequest&) = default;
};

struct PutFrontendProjectionRequest {
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_projection_revision{};
    Field<std::uint64_t> expected_revision{};
    std::string frontend{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    std::optional<JsonValue> projection{};
    std::uint32_t schema_version{};
    std::string scope{};
    std::string subject_key{};
    friend bool operator==(const PutFrontendProjectionRequest&, const PutFrontendProjectionRequest&) = default;
};

struct PutSessionRequest {
    Field<JsonValue> capabilities{};
    Field<std::string> follow_with{};
    Field<std::string> machine_name{};
    std::string session_id{};
    Field<std::string> session_name{};
    std::optional<JsonValue> transport{};
    friend bool operator==(const PutSessionRequest&, const PutSessionRequest&) = default;
};

struct QuickTerminalRequest {
    Field<double> h{};
    Field<std::string> mode{};
    Id screen{};
    Field<double> w{};
    Field<double> x{};
    Field<double> y{};
    friend bool operator==(const QuickTerminalRequest&, const QuickTerminalRequest&) = default;
};

struct ReadScreenRequest {
    Id surface{};
    friend bool operator==(const ReadScreenRequest&, const ReadScreenRequest&) = default;
};

struct ReadScreenResult {
    std::string text{};
    friend bool operator==(const ReadScreenResult&, const ReadScreenResult&) = default;
};

struct ReadScrollbackRequest {
    std::uint32_t count{};
    std::uint32_t start{};
    Id surface{};
    friend bool operator==(const ReadScrollbackRequest&, const ReadScrollbackRequest&) = default;
};

enum class RenderUnderline {
    single,
    double_,
    curly,
    dotted,
    dashed,
};

struct RenderRun {
    std::uint32_t attrs{};
    std::optional<ColorHex> bg{};
    std::optional<ColorHex> fg{};
    std::string text{};
    std::optional<RenderUnderline> underline{};
    std::optional<std::uint16_t> width_hint{};
    friend bool operator==(const RenderRun&, const RenderRun&) = default;
};

struct RenderRow {
    std::uint32_t row{};
    std::vector<RenderRun> runs{};
    friend bool operator==(const RenderRow&, const RenderRow&) = default;
};

struct ReadScrollbackResult {
    std::uint64_t epoch{};
    std::vector<RenderRow> rows{};
    std::uint32_t start{};
    std::uint32_t total{};
    friend bool operator==(const ReadScrollbackResult&, const ReadScrollbackResult&) = default;
};

struct ReattachViewRequest {
    Field<bool> counts{};
    Id surface{};
    friend bool operator==(const ReattachViewRequest&, const ReattachViewRequest&) = default;
};

struct ReattachViewResult {
    std::string participant{};
    SizeState state{};
    friend bool operator==(const ReattachViewResult&, const ReattachViewResult&) = default;
};

struct RecordNotificationDeliveryRequest {
    std::string desktop{};
    std::uint64_t notification{};
    Field<std::string> reason{};
    friend bool operator==(const RecordNotificationDeliveryRequest&, const RecordNotificationDeliveryRequest&) = default;
};

struct RegisterBrowserProviderRequest {
    BrowserProviderAuthentication authentication{};
    Field<std::string> bearer_token{};
    std::string endpoint{};
    Field<BrowserProviderHosting> hosting{};
    std::string provider_id{};
    std::vector<BrowserProviderTarget> targets{};
    friend bool operator==(const RegisterBrowserProviderRequest&, const RegisterBrowserProviderRequest&) = default;
};

struct ReleaseAttachedViewSizeRequest {
    Field<std::string> lease{};
    Id surface{};
    Field<std::string> view{};
    friend bool operator==(const ReleaseAttachedViewSizeRequest&, const ReleaseAttachedViewSizeRequest&) = default;
};

struct ReleaseSurfaceSizeRequest {
    Id surface{};
    friend bool operator==(const ReleaseSurfaceSizeRequest&, const ReleaseSurfaceSizeRequest&) = default;
};

struct ReleaseWorkspaceNamesRequest {
    friend bool operator==(const ReleaseWorkspaceNamesRequest&, const ReleaseWorkspaceNamesRequest&) = default;
};

struct ReleaseWorkspaceNamesResult {
    std::uint64_t released{};
    std::uint64_t still_pinned{};
    friend bool operator==(const ReleaseWorkspaceNamesResult&, const ReleaseWorkspaceNamesResult&) = default;
};

struct ReloadConfigRequest {
    friend bool operator==(const ReloadConfigRequest&, const ReloadConfigRequest&) = default;
};

struct ReloadConfigResult {
    std::optional<std::string> path{};
    friend bool operator==(const ReloadConfigResult&, const ReloadConfigResult&) = default;
};

struct RemoteHostAppPermissions {
    Field<bool> accessibility{};
    Field<bool> screen_recording{};
    friend bool operator==(const RemoteHostAppPermissions&, const RemoteHostAppPermissions&) = default;
};

struct RemoteHostAppRequest {
    friend bool operator==(const RemoteHostAppRequest&, const RemoteHostAppRequest&) = default;
};

struct RemoteHostAppResult {
    std::uint32_t host_pid{};
    std::string secret{};
    std::string socket{};
    friend bool operator==(const RemoteHostAppResult&, const RemoteHostAppResult&) = default;
};

struct RemoteHostCallRequest {
    std::string method{};
    Field<JsonValue> params{};
    friend bool operator==(const RemoteHostCallRequest&, const RemoteHostCallRequest&) = default;
};

struct RemoteHostConfigRequest {
    Field<RemoteHostAppPermissions> app_permissions{};
    Field<bool> computer_use{};
    Field<bool> headless{};
    Field<bool> screen_sharing{};
    friend bool operator==(const RemoteHostConfigRequest&, const RemoteHostConfigRequest&) = default;
};

struct RemoteHostStatusRequest {
    friend bool operator==(const RemoteHostStatusRequest&, const RemoteHostStatusRequest&) = default;
};

struct RemoteTerminalSnapshotRequest {
    Id surface{};
    friend bool operator==(const RemoteTerminalSnapshotRequest&, const RemoteTerminalSnapshotRequest&) = default;
};

struct RemoveScreensFromScreenGroupRequest {
    std::vector<Id> screens{};
    friend bool operator==(const RemoveScreensFromScreenGroupRequest&, const RemoveScreensFromScreenGroupRequest&) = default;
};

struct RemoveTabsFromTabGroupRequest {
    std::vector<TabRef> surfaces{};
    Field<std::string> transaction{};
    friend bool operator==(const RemoveTabsFromTabGroupRequest&, const RemoveTabsFromTabGroupRequest&) = default;
};

struct RemoveTabsFromTabGroupResult {
    std::vector<std::string> groups{};
    std::vector<Id> surfaces{};
    Json::Object additional_properties{};
    friend bool operator==(const RemoveTabsFromTabGroupResult&, const RemoveTabsFromTabGroupResult&) = default;
};

struct RenamePaneRequest {
    std::string name{};
    Id pane{};
    friend bool operator==(const RenamePaneRequest&, const RenamePaneRequest&) = default;
};

struct RenameProviderManagedWorkspaceRequest {
    std::string authority{};
    std::string key{};
    std::string name{};
    Id workspace{};
    friend bool operator==(const RenameProviderManagedWorkspaceRequest&, const RenameProviderManagedWorkspaceRequest&) = default;
};

struct RenameScreenRequest {
    std::string name{};
    Id screen{};
    friend bool operator==(const RenameScreenRequest&, const RenameScreenRequest&) = default;
};

struct RenameSurfaceRequest {
    std::string name{};
    Id surface{};
    friend bool operator==(const RenameSurfaceRequest&, const RenameSurfaceRequest&) = default;
};

struct RenameWorkspaceRequest {
    Field<std::string> expected_generation{};
    Field<std::string> expected_name_revision{};
    Field<std::uint64_t> expected_revision{};
    Field<std::string> key{};
    Field<std::string> mutation_id{};
    std::string name{};
    Field<std::string> origin{};
    std::optional<bool> release{};
    Field<NameSource> source{};
    Field<Id> workspace{};
    friend bool operator==(const RenameWorkspaceRequest&, const RenameWorkspaceRequest&) = default;
};

struct RenderCursor {
    bool blink{};
    std::optional<ColorHex> color{};
    CursorStyle style{};
    bool visible{};
    std::uint16_t x{};
    std::uint16_t y{};
    friend bool operator==(const RenderCursor&, const RenderCursor&) = default;
};

enum class RenderGraphicFormat {
    rgb,
    rgba,
};

struct RenderGraphicImage {
    Base64 data{};
    RenderGraphicFormat format{};
    std::uint64_t generation{};
    std::uint32_t height{};
    std::uint32_t id{};
    std::uint32_t width{};
    friend bool operator==(const RenderGraphicImage&, const RenderGraphicImage&) = default;
};

struct RenderGraphicPlacement {
    std::optional<std::uint16_t> anchor_col{};
    std::optional<std::uint32_t> anchor_row{};
    std::uint32_t columns{};
    std::uint32_t grid_cols{};
    std::uint32_t grid_rows{};
    std::uint32_t image_id{};
    std::uint32_t ordinal{};
    std::uint32_t pixel_height{};
    std::uint32_t pixel_width{};
    std::uint32_t placement_id{};
    std::uint32_t rows{};
    std::uint32_t source_height{};
    std::uint32_t source_width{};
    std::uint32_t source_x{};
    std::uint32_t source_y{};
    std::int32_t viewport_col{};
    std::int32_t viewport_row{};
    bool viewport_visible{};
    std::uint32_t x_offset{};
    std::uint32_t y_offset{};
    std::int32_t z{};
    friend bool operator==(const RenderGraphicPlacement&, const RenderGraphicPlacement&) = default;
};

struct RenderGraphicsDelta {
    std::uint64_t generation{};
    std::optional<std::vector<RenderGraphicImage>> images{};
    std::optional<std::vector<RenderGraphicPlacement>> placements{};
    std::optional<std::vector<std::uint32_t>> removed_image_ids{};
    friend bool operator==(const RenderGraphicsDelta&, const RenderGraphicsDelta&) = default;
};

struct RenderDeltaEvent {
    RenderCursor cursor{};
    std::optional<ColorHex> default_bg{};
    std::optional<ColorHex> default_fg{};
    bool full{};
    std::optional<RenderGraphicsDelta> graphics{};
    std::optional<std::uint64_t> history_epoch{};
    std::vector<RenderRow> rows{};
    std::optional<std::uint32_t> scrollback_rows{};
    std::optional<Size> size{};
    Id surface{};
    friend bool operator==(const RenderDeltaEvent&, const RenderDeltaEvent&) = default;
};

struct RenderGraphics {
    std::uint64_t generation{};
    std::optional<std::vector<RenderGraphicImage>> images{};
    std::vector<RenderGraphicPlacement> placements{};
    std::optional<std::vector<std::uint32_t>> removed_image_ids{};
    friend bool operator==(const RenderGraphics&, const RenderGraphics&) = default;
};

struct RenderStateEvent {
    RenderCursor cursor{};
    ColorHex default_bg{};
    ColorHex default_fg{};
    std::optional<RenderGraphics> graphics{};
    std::uint64_t history_epoch{};
    std::vector<RenderRow> rows{};
    std::uint32_t scrollback_rows{};
    Size size{};
    Id surface{};
    friend bool operator==(const RenderStateEvent&, const RenderStateEvent&) = default;
};

struct ReopenSavedScreenGroupRequest {
    std::string saved{};
    Field<Id> workspace{};
    friend bool operator==(const ReopenSavedScreenGroupRequest&, const ReopenSavedScreenGroupRequest&) = default;
};

struct ReopenSavedTabGroupRequest {
    PaneRef pane{};
    std::string saved{};
    Field<std::string> transaction{};
    friend bool operator==(const ReopenSavedTabGroupRequest&, const ReopenSavedTabGroupRequest&) = default;
};

struct ReportAgentRequest {
    Field<std::string> session{};
    AgentReportSource source{};
    AgentState state{};
    Id surface{};
    friend bool operator==(const ReportAgentRequest&, const ReportAgentRequest&) = default;
};

struct ReportAgentResult {
    std::optional<std::string> session{};
    AgentReportSource source{};
    AgentState state{};
    Id surface{};
    friend bool operator==(const ReportAgentResult&, const ReportAgentResult&) = default;
};

struct ReportFocusRequest {
    std::string client_id{};
    Id pane{};
    Field<std::uint64_t> tab{};
    friend bool operator==(const ReportFocusRequest&, const ReportFocusRequest&) = default;
};

struct SizingIdentity {
    Field<std::string> device_id{};
    Field<std::string> device_kind{};
    Field<std::string> device_name{};
    Field<std::string> display_name{};
    Field<std::string> user_id{};
    friend bool operator==(const SizingIdentity&, const SizingIdentity&) = default;
};

struct ResizeAttachedViewRequest {
    std::uint16_t cols{};
    Field<SizingIdentity> identity{};
    Field<std::string> lease{};
    std::uint16_t rows{};
    Id surface{};
    Field<std::string> view{};
    friend bool operator==(const ResizeAttachedViewRequest&, const ResizeAttachedViewRequest&) = default;
};

struct ResizeSurfaceRequest {
    std::uint16_t cols{};
    std::uint16_t rows{};
    Id surface{};
    friend bool operator==(const ResizeSurfaceRequest&, const ResizeSurfaceRequest&) = default;
};

struct ResizeSurfaceResult {
    bool accepted{};
    std::optional<std::uint64_t> reservation_id{};
    friend bool operator==(const ResizeSurfaceResult&, const ResizeSurfaceResult&) = default;
};

struct ResizedEvent {
    std::optional<TerminalColors> colors{};
    std::uint16_t cols{};
    std::optional<Base64> data{};
    std::optional<std::uint64_t> history_rows_omitted{};
    std::optional<KittyGraphicsState> kitty_graphics_state{};
    std::optional<std::vector<KittyImageAlias>> kitty_image_aliases{};
    std::optional<Base64> replay{};
    std::uint16_t rows{};
    Id surface{};
    friend bool operator==(const ResizedEvent&, const ResizedEvent&) = default;
};

struct ResolveTerminalRequest {
    Field<std::string> tab{};
    Field<std::string> terminal_id{};
    friend bool operator==(const ResolveTerminalRequest&, const ResolveTerminalRequest&) = default;
};

struct ResolveTerminalResult {
    std::optional<TerminalExit> exit{};
    std::string generation{};
    JsonValue launch_spec{};
    TerminalLifecycle lifecycle{};
    std::optional<std::string> pane_id{};
    std::string registry_id{};
    std::optional<std::string> screen_id{};
    std::optional<Id> surface{};
    std::optional<std::string> tab_id{};
    std::optional<std::vector<std::string>> tabs{};
    std::string terminal_id{};
    std::optional<std::string> terminal_incarnation{};
    std::optional<std::string> terminal_resource_id{};
    std::uint64_t terminal_revision{};
    std::optional<std::string> workspace_id{};
    std::string workspace_key{};
    friend bool operator==(const ResolveTerminalResult&, const ResolveTerminalResult&) = default;
};

struct RestartTabRequest {
    TabRef surface{};
    friend bool operator==(const RestartTabRequest&, const RestartTabRequest&) = default;
};

struct RowHeight {
    std::uint64_t height{};
    Id row{};
    friend bool operator==(const RowHeight&, const RowHeight&) = default;
};

struct RowMarkerPoint {
    std::uint16_t col{};
    std::uint64_t row_marker{};
    friend bool operator==(const RowMarkerPoint&, const RowMarkerPoint&) = default;
};

struct RunRequest {
    Field<std::vector<std::string>> argv{};
    Field<std::uint16_t> cols{};
    Field<std::string> command{};
    Field<std::string> cwd{};
    Field<std::string> key{};
    Field<std::string> name{};
    std::optional<bool> new_workspace{};
    Field<Id> pane{};
    Field<std::uint16_t> rows{};
    friend bool operator==(const RunRequest&, const RunRequest&) = default;
};

struct RunResult {
    bool already_exited{};
    std::optional<TerminalExit> exit{};
    TerminalLifecycle lifecycle{};
    std::optional<Id> pane{};
    std::optional<std::string> pane_id{};
    std::optional<Id> screen{};
    std::optional<std::string> screen_id{};
    std::optional<Id> surface{};
    std::optional<std::string> tab_id{};
    std::string terminal_id{};
    std::optional<std::string> terminal_incarnation{};
    std::optional<std::string> terminal_resource_id{};
    std::uint64_t terminal_revision{};
    std::optional<Id> workspace{};
    std::optional<std::string> workspace_id{};
    friend bool operator==(const RunResult&, const RunResult&) = default;
};

struct SaveScreenGroupRequest {
    std::string group{};
    friend bool operator==(const SaveScreenGroupRequest&, const SaveScreenGroupRequest&) = default;
};

struct SaveTabGroupRequest {
    std::string group{};
    friend bool operator==(const SaveTabGroupRequest&, const SaveTabGroupRequest&) = default;
};

struct SaveTabGroupResult {
    std::string group{};
    std::string saved{};
    Json::Object additional_properties{};
    friend bool operator==(const SaveTabGroupResult&, const SaveTabGroupResult&) = default;
};

struct ViewportSplitWidth {
    Id split{};
    double width{};
    friend bool operator==(const ViewportSplitWidth&, const ViewportSplitWidth&) = default;
};

struct Screen {
    bool active{};
    Id active_pane{};
    Field<std::string> color{};
    std::optional<std::vector<LayoutColumnNode>> columns{};
    std::optional<std::vector<FloatingPane>> floating{};
    Field<std::string> group{};
    std::optional<std::vector<Id>> hidden_dividers{};
    Field<std::string> icon{};
    Id id{};
    Layout layout{};
    std::optional<std::uint64_t> layout_revision{};
    std::optional<std::string> name{};
    std::vector<Pane> panes{};
    std::optional<bool> pinned{};
    std::optional<JsonValue> quick_terminal{};
    Field<std::string> resource_id{};
    std::optional<std::string> short_id{};
    std::optional<double> viewport_base_width{};
    std::optional<std::vector<ViewportSplitWidth>> viewport_splits{};
    std::optional<Id> zoomed_pane{};
    friend bool operator==(const Screen&, const Screen&) = default;
};

struct ScreenAddedEvent {
    Screen entity{};
    std::uint64_t index{};
    Id screen{};
    Id workspace{};
    friend bool operator==(const ScreenAddedEvent&, const ScreenAddedEvent&) = default;
};

struct ScreenChangedEvent {
    Screen entity{};
    Field<std::uint64_t> index{};
    Id screen{};
    Field<std::string> transaction{};
    Id workspace{};
    friend bool operator==(const ScreenChangedEvent&, const ScreenChangedEvent&) = default;
};

struct ScreenClosedEvent {
    Screen entity{};
    std::uint64_t index{};
    Id screen{};
    Id workspace{};
    friend bool operator==(const ScreenClosedEvent&, const ScreenClosedEvent&) = default;
};

struct ScreenDeviceChangedEvent {
    std::optional<std::string> screen_device_id{};
    friend bool operator==(const ScreenDeviceChangedEvent&, const ScreenDeviceChangedEvent&) = default;
};

struct ScreenGroupRun {
    bool collapsed{};
    std::string color{};
    std::uint64_t count{};
    Field<std::string> icon{};
    std::string id{};
    std::string name{};
    std::optional<std::string> saved_id{};
    std::vector<Id> screens{};
    std::uint64_t start{};
    friend bool operator==(const ScreenGroupRun&, const ScreenGroupRun&) = default;
};

struct ScreenRenamedEvent {
    Screen entity{};
    Id screen{};
    Id workspace{};
    friend bool operator==(const ScreenRenamedEvent&, const ScreenRenamedEvent&) = default;
};

struct ScrollChangedEvent {
    bool at_bottom{};
    std::uint64_t offset{};
    Id surface{};
    friend bool operator==(const ScrollChangedEvent&, const ScrollChangedEvent&) = default;
};

struct ScrollSurfaceRequest {
    std::int64_t delta{};
    Id surface{};
    friend bool operator==(const ScrollSurfaceRequest&, const ScrollSurfaceRequest&) = default;
};

struct SelectScreenRequest {
    Field<std::int64_t> delta{};
    Field<std::uint64_t> index{};
    friend bool operator==(const SelectScreenRequest&, const SelectScreenRequest&) = default;
};

struct SelectTabRequest {
    Field<std::int64_t> delta{};
    Field<std::uint64_t> index{};
    Field<Id> pane{};
    friend bool operator==(const SelectTabRequest&, const SelectTabRequest&) = default;
};

struct SelectWorkspaceRequest {
    Field<std::int64_t> delta{};
    Field<std::uint64_t> index{};
    friend bool operator==(const SelectWorkspaceRequest&, const SelectWorkspaceRequest&) = default;
};

struct SelectionPane {
    std::uint64_t active_tab{};
    std::uint64_t focused_at{};
    Id id{};
    friend bool operator==(const SelectionPane&, const SelectionPane&) = default;
};

struct SelectionScreen {
    bool active{};
    Id active_pane{};
    Id id{};
    std::vector<SelectionPane> panes{};
    friend bool operator==(const SelectionScreen&, const SelectionScreen&) = default;
};

struct SelectionChangedEvent {
    bool active{};
    std::optional<Id> active_workspace{};
    std::vector<SelectionScreen> screens{};
    Id workspace{};
    friend bool operator==(const SelectionChangedEvent&, const SelectionChangedEvent&) = default;
};

struct SendExpectAgent {
    Field<std::string> session{};
    friend bool operator==(const SendExpectAgent&, const SendExpectAgent&) = default;
};

struct SendKeyRequest {
    std::vector<std::string> keys{};
    Id surface{};
    friend bool operator==(const SendKeyRequest&, const SendKeyRequest&) = default;
};

struct SendRequest {
    Field<Base64> bytes{};
    Field<SendExpectAgent> expect_agent{};
    Field<std::string> expect_foreground{};
    Field<std::uint64_t> flow{};
    Field<std::string> input_id{};
    std::optional<bool> paste{};
    std::optional<bool> submit{};
    Field<Id> surface{};
    Field<std::string> terminal_id{};
    Field<std::string> text{};
    friend bool operator==(const SendRequest&, const SendRequest&) = default;
};

struct SendResult {
    std::optional<bool> duplicate{};
    std::optional<bool> queued{};
    friend bool operator==(const SendResult&, const SendResult&) = default;
};

struct ServerStatsCommandConnections {
    std::uint64_t accepted{};
    std::string kind{};
    std::uint64_t refused{};
    friend bool operator==(const ServerStatsCommandConnections&, const ServerStatsCommandConnections&) = default;
};

struct ServerStatsCommandRow {
    std::uint64_t count{};
    std::vector<std::uint64_t> hist{};
    std::string kind{};
    std::uint64_t max_ns{};
    std::string name{};
    std::uint64_t total_ns{};
    friend bool operator==(const ServerStatsCommandRow&, const ServerStatsCommandRow&) = default;
};

struct ServerStatsCommands {
    std::vector<ServerStatsCommandConnections> connections{};
    std::vector<std::uint64_t> hist_bounds_ns{};
    std::uint64_t name_limit{};
    std::uint64_t names{};
    std::vector<ServerStatsCommandRow> rows{};
    friend bool operator==(const ServerStatsCommands&, const ServerStatsCommands&) = default;
};

struct ServerStatsConnections {
    std::uint64_t accepted{};
    std::uint64_t active{};
    std::uint64_t limit{};
    std::uint64_t peak{};
    std::uint64_t refused{};
    friend bool operator==(const ServerStatsConnections&, const ServerStatsConnections&) = default;
};

struct ServerStatsDiskCheckpoints {
    std::uint64_t budget_bytes{};
    std::uint64_t bytes{};
    std::uint64_t checkpoints{};
    std::uint64_t largest_bytes{};
    bool over_budget{};
    friend bool operator==(const ServerStatsDiskCheckpoints&, const ServerStatsDiskCheckpoints&) = default;
};

struct ServerStatsDiskFile {
    std::uint64_t bytes{};
    std::uint64_t files{};
    std::string name{};
    friend bool operator==(const ServerStatsDiskFile&, const ServerStatsDiskFile&) = default;
};

struct ServerStatsDiskJournalKind {
    std::uint64_t budget_bytes_per_day{};
    std::optional<std::uint64_t> bytes_per_day{};
    std::string kind{};
    bool over_budget{};
    std::uint64_t sample_bytes{};
    std::uint64_t sample_rows{};
    friend bool operator==(const ServerStatsDiskJournalKind&, const ServerStatsDiskJournalKind&) = default;
};

struct ServerStatsDiskJournal {
    std::uint64_t estimated_live_bytes{};
    std::uint64_t first_sequence{};
    std::uint64_t head_sequence{};
    std::vector<ServerStatsDiskJournalKind> kinds{};
    std::uint64_t live_rows{};
    std::uint64_t sample_bytes{};
    std::uint64_t sample_rows{};
    std::uint64_t sample_span_ms{};
    friend bool operator==(const ServerStatsDiskJournal&, const ServerStatsDiskJournal&) = default;
};

struct ServerStatsDiskSegmentCodec {
    std::string codec{};
    std::uint64_t compressed_bytes{};
    std::uint64_t records{};
    std::uint64_t segments{};
    std::uint64_t uncompressed_bytes{};
    friend bool operator==(const ServerStatsDiskSegmentCodec&, const ServerStatsDiskSegmentCodec&) = default;
};

struct ServerStatsDiskSegmentKind {
    std::string kind{};
    std::uint64_t segments{};
    friend bool operator==(const ServerStatsDiskSegmentKind&, const ServerStatsDiskSegmentKind&) = default;
};

struct ServerStatsDiskSegments {
    std::vector<ServerStatsDiskSegmentCodec> by_codec{};
    std::uint64_t compressed_bytes{};
    std::vector<ServerStatsDiskSegmentKind> kinds{};
    std::uint64_t records{};
    std::uint64_t segments{};
    std::uint64_t uncompressed_bytes{};
    friend bool operator==(const ServerStatsDiskSegments&, const ServerStatsDiskSegments&) = default;
};

struct ServerStatsDisk {
    Field<ServerStatsDiskCheckpoints> checkpoints{};
    std::optional<std::string> error{};
    std::vector<ServerStatsDiskFile> files{};
    bool files_truncated{};
    std::uint64_t files_unlisted{};
    std::uint64_t freelist_pages{};
    std::optional<ServerStatsDiskJournal> journal{};
    std::uint64_t page_count{};
    std::uint64_t page_size{};
    std::uint64_t registry_bytes{};
    std::optional<ServerStatsDiskSegments> segments{};
    std::uint64_t shm_bytes{};
    std::uint64_t wal_bytes{};
    friend bool operator==(const ServerStatsDisk&, const ServerStatsDisk&) = default;
};

struct ServerStatsHistogram {
    std::uint64_t count{};
    std::uint64_t max{};
    std::uint64_t mean{};
    std::uint64_t p50{};
    std::uint64_t p90{};
    std::uint64_t p99{};
    friend bool operator==(const ServerStatsHistogram&, const ServerStatsHistogram&) = default;
};

struct ServerStatsHookQueue {
    std::uint64_t queued_events{};
    std::uint64_t reset_dropped_events{};
    std::uint64_t undeliverable_events{};
    friend bool operator==(const ServerStatsHookQueue&, const ServerStatsHookQueue&) = default;
};

struct ServerStatsJournalFollower {
    std::uint64_t client{};
    std::uint64_t connected_ms{};
    bool keeps_hook_rows{};
    bool keeps_report_rows{};
    std::vector<std::string> kinds{};
    std::optional<std::uint64_t> left_ms{};
    std::optional<std::string> max_sensitivity{};
    bool remote{};
    std::string stream_id{};
    friend bool operator==(const ServerStatsJournalFollower&, const ServerStatsJournalFollower&) = default;
};

struct ServerStatsJournalFollowers {
    std::vector<ServerStatsJournalFollower> followers{};
    std::uint64_t grace_ms{};
    bool hook_rows_kept{};
    std::optional<bool> journal_hook_keeps_rows{};
    std::uint64_t keep_all_ms{};
    bool report_rows_kept{};
    friend bool operator==(const ServerStatsJournalFollowers&, const ServerStatsJournalFollowers&) = default;
};

enum class ServerStatsWriterPhase {
    idle,
    waiting_lock,
    committing,
};

struct ServerStatsJournalWriter {
    ServerStatsHistogram batch_size{};
    std::uint64_t batches{};
    std::uint64_t commit_failures{};
    ServerStatsHistogram commit_lock_wait_us{};
    ServerStatsHistogram commit_us{};
    std::uint64_t deadline_expiries{};
    std::uint64_t durable_events{};
    std::uint64_t durable_queued{};
    ServerStatsWriterPhase phase{};
    std::uint64_t phase_for_us{};
    ServerStatsHistogram receipt_wait_us{};
    std::uint64_t terminal_events{};
    std::uint64_t terminal_queued{};
    friend bool operator==(const ServerStatsJournalWriter&, const ServerStatsJournalWriter&) = default;
};

struct ServerStatsLockHolder {
    std::uint64_t held_for_us{};
    std::string site{};
    friend bool operator==(const ServerStatsLockHolder&, const ServerStatsLockHolder&) = default;
};

struct ServerStatsLockSiteDetail {
    std::uint64_t acquisitions{};
    std::uint64_t hold_max_us{};
    std::uint64_t hold_p99_us{};
    std::uint64_t hold_total_us{};
    std::string site{};
    std::uint64_t wait_max_us{};
    std::uint64_t wait_p99_us{};
    std::uint64_t wait_total_us{};
    friend bool operator==(const ServerStatsLockSiteDetail&, const ServerStatsLockSiteDetail&) = default;
};

struct ServerStatsLockStall {
    std::optional<std::string> blocker{};
    std::uint64_t waited_us{};
    std::string waiter{};
    friend bool operator==(const ServerStatsLockStall&, const ServerStatsLockStall&) = default;
};

struct ServerStatsLockDetail {
    std::vector<ServerStatsLockSiteDetail> by_hold_p99{};
    std::vector<ServerStatsLockSiteDetail> by_hold_total{};
    std::uint64_t contended_acquisitions{};
    ServerStatsHistogram hold_us{};
    std::optional<ServerStatsLockHolder> holder{};
    std::optional<ServerStatsLockStall> last_stall{};
    std::uint64_t sites{};
    std::uint64_t stalls{};
    ServerStatsHistogram wait_us{};
    friend bool operator==(const ServerStatsLockDetail&, const ServerStatsLockDetail&) = default;
};

struct ServerStatsLockSite {
    std::uint64_t acquisitions{};
    std::uint64_t hold_max_us{};
    std::uint64_t hold_total_us{};
    std::string site{};
    friend bool operator==(const ServerStatsLockSite&, const ServerStatsLockSite&) = default;
};

struct ServerStatsLocks {
    ServerStatsLockDetail registry{};
    ServerStatsLockDetail state{};
    friend bool operator==(const ServerStatsLocks&, const ServerStatsLocks&) = default;
};

struct ServerStatsRegistryLock {
    std::uint64_t contended_acquisitions{};
    ServerStatsHistogram hold_us{};
    std::optional<ServerStatsLockHolder> holder{};
    std::optional<ServerStatsLockStall> last_stall{};
    std::uint64_t stalls{};
    std::vector<ServerStatsLockSite> top_sites{};
    ServerStatsHistogram wait_us{};
    friend bool operator==(const ServerStatsRegistryLock&, const ServerStatsRegistryLock&) = default;
};

struct ServerStatsRequest {
    Field<std::vector<std::string>> include{};
    std::optional<bool> restore_progress{};
    friend bool operator==(const ServerStatsRequest&, const ServerStatsRequest&) = default;
};

struct ServerStatsResourceProjection {
    ServerStatsHistogram commit_apply_us{};
    ServerStatsHistogram commit_journal_us{};
    ServerStatsHistogram commit_prune_us{};
    ServerStatsHistogram commit_us{};
    std::uint64_t commits{};
    std::uint64_t crosscheck_mismatches{};
    std::uint64_t crosschecks{};
    ServerStatsHistogram diff_us{};
    std::uint64_t full_projections{};
    ServerStatsHistogram index_us{};
    ServerStatsHistogram journaled_changes{};
    ServerStatsHistogram projected_changes{};
    std::uint64_t projections{};
    ServerStatsHistogram read_us{};
    std::uint64_t scope_fallbacks{};
    std::uint64_t scoped_projections{};
    ServerStatsHistogram written_changes{};
    friend bool operator==(const ServerStatsResourceProjection&, const ServerStatsResourceProjection&) = default;
};

struct ServerStatsWritePath {
    std::uint64_t effect_intent_batches{};
    std::uint64_t effect_intent_failures{};
    std::uint64_t effect_intents{};
    std::optional<std::uint64_t> registry_wal_file_bytes{};
    std::optional<std::uint64_t> registry_wal_file_high_water_bytes{};
    std::optional<std::uint64_t> registry_wal_frame_bytes{};
    std::uint64_t request_effect_commits{};
    std::optional<std::uint64_t> wal_commits{};
    std::optional<std::uint64_t> wal_synced_commits{};
    std::uint64_t writer_registry_locks{};
    friend bool operator==(const ServerStatsWritePath&, const ServerStatsWritePath&) = default;
};

struct ServerStatsResult {
    std::optional<ServerStatsCommands> commands{};
    ServerStatsConnections connections{};
    std::optional<ServerStatsDisk> disk{};
    std::optional<ServerStatsHookQueue> hook_queue{};
    std::optional<ServerStatsJournalFollowers> journal_followers{};
    std::optional<ServerStatsJournalWriter> journal_writer{};
    std::optional<ServerStatsLocks> locks{};
    ServerStatsRegistryLock registry_lock{};
    std::optional<ServerStatsResourceProjection> resource_projection{};
    std::uint32_t schema{};
    std::uint64_t uptime_ms{};
    std::optional<ServerStatsWritePath> write_path{};
    friend bool operator==(const ServerStatsResult&, const ServerStatsResult&) = default;
};

struct SetAttachVisibilityRequest {
    Id surface{};
    bool visible{};
    friend bool operator==(const SetAttachVisibilityRequest&, const SetAttachVisibilityRequest&) = default;
};

struct SetAttachVisibilityResult {
    std::uint32_t viewers{};
    friend bool operator==(const SetAttachVisibilityResult&, const SetAttachVisibilityResult&) = default;
};

struct SetCellPixelsRequest {
    std::uint16_t height_px{};
    std::uint16_t width_px{};
    friend bool operator==(const SetCellPixelsRequest&, const SetCellPixelsRequest&) = default;
};

struct SetCellPixelsResult {
    std::vector<CellPixelFailure> failures{};
    std::vector<CellPixelResize> resizes{};
    friend bool operator==(const SetCellPixelsResult&, const SetCellPixelsResult&) = default;
};

struct SetClientInfoRequest {
    Field<std::uint32_t> api_revision{};
    Field<std::string> api_version{};
    Field<std::vector<std::string>> capabilities{};
    Field<std::string> device_id{};
    Field<std::string> device_kind{};
    Field<std::string> device_name{};
    Field<std::string> display_name{};
    Field<std::string> install{};
    Field<std::string> kind{};
    Field<std::string> name{};
    Field<bool> remote{};
    Field<std::string> user_id{};
    Field<std::string> version{};
    friend bool operator==(const SetClientInfoRequest&, const SetClientInfoRequest&) = default;
};

struct SetClientInfoResult {
    std::optional<std::uint32_t> api_revision{};
    std::optional<std::string> api_version{};
    friend bool operator==(const SetClientInfoResult&, const SetClientInfoResult&) = default;
};

struct SetClientSizingRequest {
    Field<std::uint64_t> client{};
    bool enabled{};
    std::optional<bool> exclusive{};
    Id surface{};
    friend bool operator==(const SetClientSizingRequest&, const SetClientSizingRequest&) = default;
};

struct SetColumnDockRequest {
    bool dock{};
    Field<std::string> edge{};
    Field<std::string> mode{};
    Id pane{};
    Field<bool> permanent{};
    Field<bool> pinned{};
    Field<std::string> role{};
    Field<std::uint64_t> transaction{};
    friend bool operator==(const SetColumnDockRequest&, const SetColumnDockRequest&) = default;
};

struct SetDefaultColorsRequest {
    Field<ColorHex> bg{};
    std::optional<bool> complete{};
    Field<ColorHex> cursor{};
    Field<bool> cursor_blink{};
    Field<CursorStyle> cursor_style{};
    Field<ColorHex> fg{};
    Field<std::map<std::string, ColorHex, std::less<>>> palette{};
    Field<ColorHex> selection_bg{};
    Field<ColorHex> selection_fg{};
    friend bool operator==(const SetDefaultColorsRequest&, const SetDefaultColorsRequest&) = default;
};

struct SetDividerVisibleRequest {
    Id split{};
    Field<std::uint64_t> transaction{};
    bool visible{};
    friend bool operator==(const SetDividerVisibleRequest&, const SetDividerVisibleRequest&) = default;
};

struct SetFrontendBrowserHistoryRequest {
    std::optional<JsonValue> history{};
    Id surface{};
    friend bool operator==(const SetFrontendBrowserHistoryRequest&, const SetFrontendBrowserHistoryRequest&) = default;
};

struct SetHostSizePolicyRequest {
    HostSizePolicyRequest policy{};
    friend bool operator==(const SetHostSizePolicyRequest&, const SetHostSizePolicyRequest&) = default;
};

struct SetHostSizePolicyResult {
    HostSizePolicy policy{};
    friend bool operator==(const SetHostSizePolicyResult&, const SetHostSizePolicyResult&) = default;
};

struct SetLayoutSizesRequest {
    Field<std::uint64_t> expected_layout_revision{};
    std::uint64_t transaction{};
    std::vector<LayoutSizeValue> values{};
    friend bool operator==(const SetLayoutSizesRequest&, const SetLayoutSizesRequest&) = default;
};

struct SetPersonalTerminalRequest {
    std::string session_id{};
    std::string terminal_key{};
    Field<std::string> theme{};
    friend bool operator==(const SetPersonalTerminalRequest&, const SetPersonalTerminalRequest&) = default;
};

struct SetPersonalWorkspaceRequest {
    Field<std::string> browser_profile_id{};
    Field<std::string> group{};
    Field<std::uint64_t> index{};
    Field<bool> remote_localhost{};
    std::string session_id{};
    Field<std::string> theme{};
    std::string workspace_key{};
    friend bool operator==(const SetPersonalWorkspaceRequest&, const SetPersonalWorkspaceRequest&) = default;
};

struct SetProfileFollowsRequest {
    std::string profile{};
    std::vector<std::string> session_ids{};
    friend bool operator==(const SetProfileFollowsRequest&, const SetProfileFollowsRequest&) = default;
};

struct SetRatioRequest {
    SplitDirection dir{};
    Id pane{};
    float ratio{};
    friend bool operator==(const SetRatioRequest&, const SetRatioRequest&) = default;
};

struct SetRowHeightsRequest {
    Id column{};
    Field<std::uint64_t> expected_layout_revision{};
    std::optional<bool> fit{};
    std::vector<RowHeight> heights{};
    Field<std::uint64_t> transaction{};
    friend bool operator==(const SetRowHeightsRequest&, const SetRowHeightsRequest&) = default;
};

struct SetScreenMetadataRequest {
    Field<std::string> color{};
    Field<std::string> icon{};
    Id screen{};
    friend bool operator==(const SetScreenMetadataRequest&, const SetScreenMetadataRequest&) = default;
};

struct SetScreenPinnedRequest {
    bool pinned{};
    Id screen{};
    friend bool operator==(const SetScreenPinnedRequest&, const SetScreenPinnedRequest&) = default;
};

struct SetSessionIconRequest {
    std::optional<std::string> icon{};
    std::string session_id{};
    friend bool operator==(const SetSessionIconRequest&, const SetSessionIconRequest&) = default;
};

struct SetSizeCountsRequest {
    Field<std::uint64_t> client{};
    Field<bool> counts{};
    Field<std::string> lease{};
    Field<std::string> participant{};
    Id surface{};
    Field<std::string> view{};
    friend bool operator==(const SetSizeCountsRequest&, const SetSizeCountsRequest&) = default;
};

struct SetSizeCountsResult {
    std::optional<bool> changed{};
    ViewAttachmentOutcome outcome{};
    std::optional<std::string> participant{};
    friend bool operator==(const SetSizeCountsResult&, const SetSizeCountsResult&) = default;
};

struct SetSizePolicyRequest {
    Field<SizePolicy> policy{};
    Field<Id> surface{};
    Field<Id> workspace{};
    friend bool operator==(const SetSizePolicyRequest&, const SetSizePolicyRequest&) = default;
};

struct SetSizePolicyResult {
    std::optional<SizeState> state{};
    friend bool operator==(const SetSizePolicyResult&, const SetSizePolicyResult&) = default;
};

struct SetSplitRatioRequest {
    Field<std::uint64_t> expected_layout_revision{};
    float ratio{};
    Id split{};
    Field<std::uint64_t> transaction{};
    friend bool operator==(const SetSplitRatioRequest&, const SetSplitRatioRequest&) = default;
};

struct SetTabPinnedRequest {
    bool pinned{};
    Id surface{};
    friend bool operator==(const SetTabPinnedRequest&, const SetTabPinnedRequest&) = default;
};

struct SetTerminalCommandHistoryRequest {
    bool enabled{};
    Field<std::uint32_t> retention_days{};
    friend bool operator==(const SetTerminalCommandHistoryRequest&, const SetTerminalCommandHistoryRequest&) = default;
};

struct SetTerminalIdlePolicyRequest {
    Field<std::uint64_t> idle_close_seconds{};
    Field<Id> surface{};
    Field<std::string> terminal_id{};
    friend bool operator==(const SetTerminalIdlePolicyRequest&, const SetTerminalIdlePolicyRequest&) = default;
};

struct SetTerminalIdlePolicyResult {
    std::optional<std::uint64_t> idle_close_seconds{};
    std::string terminal_id{};
    friend bool operator==(const SetTerminalIdlePolicyResult&, const SetTerminalIdlePolicyResult&) = default;
};

struct SetTerminalKeepRequest {
    bool keep{};
    Field<Id> surface{};
    Field<std::string> terminal_id{};
    friend bool operator==(const SetTerminalKeepRequest&, const SetTerminalKeepRequest&) = default;
};

struct SetTerminalKeepResult {
    bool keep{};
    std::string terminal_id{};
    Field<std::string> terminal_resource_id{};
    friend bool operator==(const SetTerminalKeepResult&, const SetTerminalKeepResult&) = default;
};

struct SetTerminalTailPinRequest {
    bool pinned{};
    Field<Id> surface{};
    Field<std::string> terminal{};
    friend bool operator==(const SetTerminalTailPinRequest&, const SetTerminalTailPinRequest&) = default;
};

struct SetTerminalTailPinResult {
    bool pinned{};
    std::string terminal{};
    friend bool operator==(const SetTerminalTailPinResult&, const SetTerminalTailPinResult&) = default;
};

struct SetViewportPaneWidthRequest {
    Field<std::uint64_t> expected_layout_revision{};
    Id pane{};
    Field<std::uint64_t> transaction{};
    float width{};
    friend bool operator==(const SetViewportPaneWidthRequest&, const SetViewportPaneWidthRequest&) = default;
};

struct SetWindowTitleRequest {
    std::string title{};
    friend bool operator==(const SetWindowTitleRequest&, const SetWindowTitleRequest&) = default;
};

struct SetWorkspaceLabelRequest {
    Field<std::string> key{};
    Field<std::string> label{};
    Field<Id> workspace{};
    friend bool operator==(const SetWorkspaceLabelRequest&, const SetWorkspaceLabelRequest&) = default;
};

struct SetWorkspaceMetadataRequest {
    Field<std::string> color{};
    Field<std::string> expected_generation{};
    Field<std::uint64_t> expected_revision{};
    Field<std::string> icon{};
    Field<bool> keep_awake{};
    Field<std::string> key{};
    Field<bool> marked_unread{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    Field<bool> pinned{};
    Field<std::string> title{};
    Field<Id> workspace{};
    friend bool operator==(const SetWorkspaceMetadataRequest&, const SetWorkspaceMetadataRequest&) = default;
};

enum class SettingsChangedEventOrigin {
    user,
    cli,
    mcp,
    script,
    remote,
    app,
    file,
};

struct SettingsChangedEvent {
    std::vector<std::string> keys{};
    SettingsChangedEventOrigin origin{};
    std::uint64_t revision{};
    friend bool operator==(const SettingsChangedEvent&, const SettingsChangedEvent&) = default;
};

struct ShellReadRequest {
    std::optional<std::uint64_t> after{};
    std::string run{};
    Field<std::uint64_t> wait_ms{};
    friend bool operator==(const ShellReadRequest&, const ShellReadRequest&) = default;
};

struct ShellRunRequest {
    std::string command{};
    Field<std::string> cwd{};
    Field<std::string> run{};
    Field<std::string> scope{};
    friend bool operator==(const ShellRunRequest&, const ShellRunRequest&) = default;
};

struct ShellStopRequest {
    std::string run{};
    friend bool operator==(const ShellStopRequest&, const ShellStopRequest&) = default;
};

struct ShutdownDaemonRequest {
    std::optional<bool> end_terminals{};
    std::optional<bool> force{};
    std::string generation{};
    Field<std::string> hand_listener_to{};
    std::optional<bool> if_idle{};
    std::optional<bool> keep_layout{};
    std::uint32_t pid{};
    Field<bool> restart{};
    friend bool operator==(const ShutdownDaemonRequest&, const ShutdownDaemonRequest&) = default;
};

struct ShutdownDaemonResult {
    Field<std::uint64_t> ended_terminals{};
    std::string generation{};
    std::uint32_t pid{};
    friend bool operator==(const ShutdownDaemonResult&, const ShutdownDaemonResult&) = default;
};

struct SidebarDocChangedEvent {
    std::vector<JsonValue> changes{};
    std::string previous_revision{};
    std::string revision{};
    friend bool operator==(const SidebarDocChangedEvent&, const SidebarDocChangedEvent&) = default;
};

struct SidebarPluginRequest {
    std::uint16_t cols{};
    std::optional<bool> relaunch{};
    std::uint16_t rows{};
    friend bool operator==(const SidebarPluginRequest&, const SidebarPluginRequest&) = default;
};

struct SidebarPluginResult {
    std::optional<std::string> error{};
    std::optional<std::uint64_t> retry_after_ms{};
    std::optional<Id> surface{};
    friend bool operator==(const SidebarPluginResult&, const SidebarPluginResult&) = default;
};

struct SizeStateEvent {
    std::optional<std::string> self_participant{};
    SizeState state{};
    Id surface{};
    friend bool operator==(const SizeStateEvent&, const SizeStateEvent&) = default;
};

struct SnapshotRequestHave {
    Field<std::uint64_t> generation{};
    Field<std::uint64_t> offset{};
    Field<std::uint16_t> snapshot_version{};
    friend bool operator==(const SnapshotRequestHave&, const SnapshotRequestHave&) = default;
};

struct SnapshotRequestRequest {
    Field<SnapshotRequestHave> have{};
    Field<std::string> reason{};
    Field<std::string> request_id{};
    Id surface{};
    friend bool operator==(const SnapshotRequestRequest&, const SnapshotRequestRequest&) = default;
};

enum class SnapshotRequestResultStatus {
    accepted,
    collapsed,
    snapshot_throttled,
};

struct SnapshotRequestResult {
    Field<std::string> reason{};
    Field<std::string> request_id{};
    Field<std::uint64_t> retry_after_ms{};
    SnapshotRequestResultStatus status{};
    Id surface{};
    friend bool operator==(const SnapshotRequestResult&, const SnapshotRequestResult&) = default;
};

struct SplitRequest {
    Field<Id> around{};
    std::optional<bool> before{};
    Field<std::uint16_t> cols{};
    Field<std::string> cwd{};
    SplitDirection dir{};
    Field<std::map<std::string, std::string, std::less<>>> env{};
    std::optional<bool> keep{};
    Field<PaneKind> kind{};
    Id pane{};
    Field<std::string> pane_id{};
    Field<std::uint16_t> rows{};
    Field<std::vector<std::string>> shell_args{};
    Field<SplitSizingPolicy> sizing{};
    Field<std::string> split_id{};
    Field<std::string> tab_id{};
    Field<std::string> terminal_id{};
    Field<std::string> url{};
    friend bool operator==(const SplitRequest&, const SplitRequest&) = default;
};

struct StashChangedEvent {
    std::uint64_t revision{};
    friend bool operator==(const StashChangedEvent&, const StashChangedEvent&) = default;
};

struct StatusEvent {
    std::string message{};
    friend bool operator==(const StatusEvent&, const StatusEvent&) = default;
};

struct SubscribeActivityRequest {
    friend bool operator==(const SubscribeActivityRequest&, const SubscribeActivityRequest&) = default;
};

enum class SubscribeRequestTreeEvents {
    coarse,
    deltas,
};

struct SubscribeRequest {
    Field<Id> surface{};
    Field<SubscribeRequestTreeEvents> tree_events{};
    friend bool operator==(const SubscribeRequest&, const SubscribeRequest&) = default;
};

struct SurfaceExitedEvent {
    Id surface{};
    friend bool operator==(const SurfaceExitedEvent&, const SurfaceExitedEvent&) = default;
};

struct SurfaceOutputEvent {
    Id surface{};
    friend bool operator==(const SurfaceOutputEvent&, const SurfaceOutputEvent&) = default;
};

struct SurfaceResizeFailedEvent {
    std::uint16_t cols{};
    std::string error{};
    std::optional<std::uint64_t> reservation_id{};
    std::optional<std::uint64_t> retry_after_ms{};
    std::uint16_t rows{};
    Id surface{};
    friend bool operator==(const SurfaceResizeFailedEvent&, const SurfaceResizeFailedEvent&) = default;
};

struct SurfaceResizedEvent {
    std::uint16_t cols{};
    std::optional<std::uint64_t> reservation_id{};
    std::uint16_t rows{};
    Id surface{};
    friend bool operator==(const SurfaceResizedEvent&, const SurfaceResizedEvent&) = default;
};

struct SurfaceResult {
    Field<std::string> pane_id{};
    std::optional<std::string> screen_id{};
    Id surface{};
    Field<std::string> tab_id{};
    Field<std::string> terminal_id{};
    Field<std::string> terminal_incarnation{};
    std::optional<std::string> terminal_resource_id{};
    std::optional<std::string> transaction{};
    std::optional<std::string> workspace_id{};
    friend bool operator==(const SurfaceResult&, const SurfaceResult&) = default;
};

struct SwapPaneRequest {
    Field<PaneDirection> dir{};
    Id pane{};
    Field<Id> target{};
    friend bool operator==(const SwapPaneRequest&, const SwapPaneRequest&) = default;
};

struct TabAddedEvent {
    Tab entity{};
    std::uint64_t index{};
    Id pane{};
    Id screen{};
    Id surface{};
    Field<std::string> transaction{};
    Id workspace{};
    friend bool operator==(const TabAddedEvent&, const TabAddedEvent&) = default;
};

struct TabChangedEvent {
    Tab entity{};
    Field<std::uint64_t> index{};
    Id pane{};
    Id screen{};
    Id surface{};
    Field<std::string> transaction{};
    Id workspace{};
    friend bool operator==(const TabChangedEvent&, const TabChangedEvent&) = default;
};

struct TabClosedEvent {
    Tab entity{};
    std::uint64_t index{};
    Id pane{};
    Id screen{};
    Id surface{};
    Id workspace{};
    friend bool operator==(const TabClosedEvent&, const TabClosedEvent&) = default;
};

struct TabGroupRecord {
    bool collapsed{};
    std::string color{};
    std::string id{};
    std::string name{};
    std::optional<std::string> saved_id{};
    Json::Object additional_properties{};
    friend bool operator==(const TabGroupRecord&, const TabGroupRecord&) = default;
};

struct TabGroupOutcome {
    std::optional<TabGroupRecord> group{};
    std::optional<Id> pane{};
    std::vector<Id> surfaces{};
    std::optional<Id> workspace{};
    Json::Object additional_properties{};
    friend bool operator==(const TabGroupOutcome&, const TabGroupOutcome&) = default;
};

struct TabRenamedEvent {
    Tab entity{};
    Id pane{};
    Id screen{};
    Id surface{};
    Id workspace{};
    friend bool operator==(const TabRenamedEvent&, const TabRenamedEvent&) = default;
};

enum class TerminalClipboardHostKind {
    local,
    remote,
    cloud,
};

struct TerminalClipboardHost {
    TerminalClipboardHostKind kind{};
    std::optional<std::string> name{};
    friend bool operator==(const TerminalClipboardHost&, const TerminalClipboardHost&) = default;
};

enum class TerminalClipboardLocation {
    standard,
    selection,
    primary,
};

struct TerminalClipboardReadCancelledEvent {
    std::string request_id{};
    friend bool operator==(const TerminalClipboardReadCancelledEvent&, const TerminalClipboardReadCancelledEvent&) = default;
};

struct TerminalClipboardReadEvent {
    TerminalClipboardHost host{};
    TerminalClipboardLocation location{};
    std::string request_id{};
    std::string terminal_id{};
    friend bool operator==(const TerminalClipboardReadEvent&, const TerminalClipboardReadEvent&) = default;
};

struct TerminalClipboardReplyRequest {
    std::string request_id{};
    Field<std::string> text{};
    friend bool operator==(const TerminalClipboardReplyRequest&, const TerminalClipboardReplyRequest&) = default;
};

struct TerminalClipboardReplyResult {
    bool accepted{};
    bool granted{};
    friend bool operator==(const TerminalClipboardReplyResult&, const TerminalClipboardReplyResult&) = default;
};

struct TerminalClipboardSubscribeRequest {
    std::vector<std::string> terminal_ids{};
    friend bool operator==(const TerminalClipboardSubscribeRequest&, const TerminalClipboardSubscribeRequest&) = default;
};

struct TerminalClipboardSubscribeResult {
    bool clipboard_read_ready{};
    friend bool operator==(const TerminalClipboardSubscribeResult&, const TerminalClipboardSubscribeResult&) = default;
};

struct TerminalCommandContext {
    std::optional<std::string> command{};
    std::optional<std::string> cwd{};
    std::optional<std::int32_t> exit_code{};
    std::string output{};
    std::string text{};
    bool truncated{};
    friend bool operator==(const TerminalCommandContext&, const TerminalCommandContext&) = default;
};

enum class TerminalCommandContextIntent {
    context,
    fix,
};

struct TerminalCommandContextRequest {
    std::optional<TerminalCommandContextIntent> intent{};
    Id surface{};
    friend bool operator==(const TerminalCommandContextRequest&, const TerminalCommandContextRequest&) = default;
};

struct TerminalCommandContextResult {
    std::optional<TerminalCommandContext> context{};
    friend bool operator==(const TerminalCommandContextResult&, const TerminalCommandContextResult&) = default;
};

struct TerminalCommandDeleteResult {
    std::uint64_t deleted{};
    friend bool operator==(const TerminalCommandDeleteResult&, const TerminalCommandDeleteResult&) = default;
};

struct TerminalCommandHistoryResult {
    bool enabled{};
    std::uint32_t retention_days{};
    friend bool operator==(const TerminalCommandHistoryResult&, const TerminalCommandHistoryResult&) = default;
};

struct TerminalCommandRecord {
    std::optional<std::string> command{};
    std::optional<std::string> cwd{};
    std::string duration_ms{};
    std::optional<std::int32_t> exit_code{};
    std::string id{};
    std::string started_at_ms{};
    std::string terminal_id{};
    friend bool operator==(const TerminalCommandRecord&, const TerminalCommandRecord&) = default;
};

struct TerminalCommandList {
    std::vector<TerminalCommandRecord> commands{};
    std::string deletions{};
    std::string registry_id{};
    std::uint32_t retention_days{};
    bool truncated{};
    friend bool operator==(const TerminalCommandList&, const TerminalCommandList&) = default;
};

struct TerminalEventsRequest {
    std::optional<std::uint64_t> after_revision{};
    friend bool operator==(const TerminalEventsRequest&, const TerminalEventsRequest&) = default;
};

struct TerminalRegistryEvent {
    std::string kind{};
    std::string mutation_id{};
    std::string origin{};
    JsonValue result{};
    std::string terminal_id{};
    std::uint64_t terminal_revision{};
    std::string workspace_key{};
    friend bool operator==(const TerminalRegistryEvent&, const TerminalRegistryEvent&) = default;
};

struct TerminalEventsResult {
    std::vector<TerminalRegistryEvent> events{};
    std::string generation{};
    std::string registry_id{};
    std::uint64_t terminal_revision{};
    friend bool operator==(const TerminalEventsResult&, const TerminalEventsResult&) = default;
};

struct TerminalFindRequest {
    Field<std::uint64_t> before{};
    std::optional<bool> case_sensitive{};
    Field<std::uint64_t> epoch{};
    Field<std::uint64_t> max_matches{};
    Field<std::uint64_t> page_rows{};
    std::string query{};
    std::optional<bool> regex{};
    Id surface{};
    std::optional<bool> whole_word{};
    friend bool operator==(const TerminalFindRequest&, const TerminalFindRequest&) = default;
};

struct TerminalHistoryPage {
    std::string data{};
    std::uint64_t marker{};
    std::uint16_t rows{};
    friend bool operator==(const TerminalHistoryPage&, const TerminalHistoryPage&) = default;
};

struct TerminalHistoryPagesResult {
    bool done{};
    std::uint64_t marker_epoch{};
    Field<std::uint64_t> next_before{};
    std::vector<TerminalHistoryPage> pages{};
    std::uint16_t snapshot_version{};
    Id surface{};
    friend bool operator==(const TerminalHistoryPagesResult&, const TerminalHistoryPagesResult&) = default;
};

struct TerminalHistoryRequest {
    Field<std::uint64_t> before{};
    std::uint64_t marker_epoch{};
    Field<std::uint64_t> max_bytes{};
    Id surface{};
    friend bool operator==(const TerminalHistoryRequest&, const TerminalHistoryRequest&) = default;
};

struct TerminalInputUnclaimedEvent {
    Base64 bytes_base64{};
    std::string reason{};
    std::string terminal_id{};
    friend bool operator==(const TerminalInputUnclaimedEvent&, const TerminalInputUnclaimedEvent&) = default;
};

struct TerminalLastCommand {
    std::string command{};
    std::string ended_at_ms{};
    std::optional<std::int32_t> exit_code{};
    std::string started_at_ms{};
    friend bool operator==(const TerminalLastCommand&, const TerminalLastCommand&) = default;
};

struct TerminalLastCommandRequest {
    Field<Id> surface{};
    Field<std::string> terminal_id{};
    friend bool operator==(const TerminalLastCommandRequest&, const TerminalLastCommandRequest&) = default;
};

struct TerminalLastCommandResult {
    std::optional<TerminalLastCommand> last_command{};
    std::string terminal_id{};
    friend bool operator==(const TerminalLastCommandResult&, const TerminalLastCommandResult&) = default;
};

struct TerminalPlacement {
    bool already_exited{};
    std::optional<TerminalExit> exit{};
    std::string generation{};
    std::string key{};
    TerminalLifecycle lifecycle{};
    std::optional<Id> pane{};
    std::optional<std::string> pane_id{};
    std::string registry_id{};
    bool replayed{};
    std::optional<Id> screen{};
    std::optional<std::string> screen_id{};
    std::optional<Id> surface{};
    std::optional<std::string> tab_id{};
    std::string terminal_id{};
    std::optional<std::string> terminal_incarnation{};
    std::optional<std::string> terminal_resource_id{};
    std::uint64_t terminal_revision{};
    std::optional<Id> workspace{};
    std::optional<std::string> workspace_id{};
    friend bool operator==(const TerminalPlacement&, const TerminalPlacement&) = default;
};

struct TerminalPortsListener {
    std::string bound{};
    std::string host{};
    std::uint16_t port{};
    std::string url{};
    friend bool operator==(const TerminalPortsListener&, const TerminalPortsListener&) = default;
};

struct TerminalPortsRequest {
    Id surface{};
    friend bool operator==(const TerminalPortsRequest&, const TerminalPortsRequest&) = default;
};

struct TerminalPortsResult {
    std::vector<std::uint16_t> closed{};
    std::vector<TerminalPortsListener> listeners{};
    Id surface{};
    friend bool operator==(const TerminalPortsResult&, const TerminalPortsResult&) = default;
};

struct TerminalReadRangeRequest {
    Field<std::string> format{};
    RowMarkerPoint from{};
    std::uint64_t marker_epoch{};
    Field<std::uint64_t> max_bytes{};
    Id surface{};
    RowMarkerPoint to{};
    friend bool operator==(const TerminalReadRangeRequest&, const TerminalReadRangeRequest&) = default;
};

struct TerminalReadRangeResult {
    Id surface{};
    std::string text{};
    bool truncated{};
    friend bool operator==(const TerminalReadRangeResult&, const TerminalReadRangeResult&) = default;
};

struct TerminalReapedEvent {
    std::uint64_t grace_ms{};
    std::optional<std::string> terminal{};
    std::string terminal_id{};
    friend bool operator==(const TerminalReapedEvent&, const TerminalReapedEvent&) = default;
};

struct TerminalRegistryChangedEvent {
    std::string generation{};
    std::string registry_id{};
    std::uint64_t terminal_revision{};
    friend bool operator==(const TerminalRegistryChangedEvent&, const TerminalRegistryChangedEvent&) = default;
};

struct TerminalResourceHost {
    std::uint64_t cpu_ns{};
    std::uint64_t memory_bytes{};
    std::uint32_t pid{};
    friend bool operator==(const TerminalResourceHost&, const TerminalResourceHost&) = default;
};

struct TerminalResourceProcess {
    std::uint64_t cpu_ns{};
    std::uint64_t memory_bytes{};
    std::string name{};
    std::uint32_t pid{};
    std::uint32_t ppid{};
    friend bool operator==(const TerminalResourceProcess&, const TerminalResourceProcess&) = default;
};

struct TerminalResources {
    std::optional<TerminalResourceHost> host{};
    std::optional<std::uint32_t> pid{};
    std::vector<TerminalResourceProcess> processes{};
    Id surface{};
    std::optional<std::string> terminal_id{};
    bool truncated{};
    friend bool operator==(const TerminalResources&, const TerminalResources&) = default;
};

struct TerminalResourcesRequest {
    Field<std::vector<Id>> surfaces{};
    friend bool operator==(const TerminalResourcesRequest&, const TerminalResourcesRequest&) = default;
};

struct TerminalResourcesResult {
    std::vector<Id> missing{};
    std::uint64_t sampled_at_ns{};
    std::vector<TerminalResources> terminals{};
    friend bool operator==(const TerminalResourcesResult&, const TerminalResourcesResult&) = default;
};

struct TerminalResumeCommandRequest {
    Field<std::string> command{};
    Field<Id> surface{};
    Field<std::string> terminal_id{};
    friend bool operator==(const TerminalResumeCommandRequest&, const TerminalResumeCommandRequest&) = default;
};

struct TerminalResumeCommandResult {
    std::optional<std::string> command{};
    std::string terminal_id{};
    friend bool operator==(const TerminalResumeCommandResult&, const TerminalResumeCommandResult&) = default;
};

struct TitleChangedEvent {
    Field<std::string> activity{};
    Id surface{};
    std::optional<std::string> text{};
    std::optional<std::string> title{};
    friend bool operator==(const TitleChangedEvent&, const TitleChangedEvent&) = default;
};

enum class WorkspaceKind {
    normal,
    home,
    app,
    dock,
};

struct Workspace {
    bool active{};
    Field<std::string> app{};
    Field<std::string> color{};
    Field<std::string> group{};
    std::optional<std::string> h{};
    Field<std::string> icon{};
    Id id{};
    std::optional<bool> keep_awake{};
    std::optional<std::string> key{};
    std::optional<WorkspaceKind> kind{};
    Field<std::string> label{};
    std::optional<bool> marked_unread{};
    std::string name{};
    std::optional<std::string> name_revision{};
    std::optional<NameSource> name_source{};
    std::optional<bool> pinned{};
    std::optional<bool> recovered{};
    Field<std::string> resource_id{};
    std::optional<std::vector<ScreenGroupRun>> screen_groups{};
    std::vector<Screen> screens{};
    std::optional<std::string> short_id{};
    Field<std::string> title{};
    std::optional<std::uint64_t> unread_count{};
    friend bool operator==(const Workspace&, const Workspace&) = default;
};

struct WorkspaceGroup {
    bool collapsed{};
    std::optional<std::string> color{};
    std::string id{};
    std::uint64_t index{};
    std::string name{};
    friend bool operator==(const WorkspaceGroup&, const WorkspaceGroup&) = default;
};

struct Tree {
    std::optional<std::vector<Workspace>> changed{};
    std::optional<bool> delta{};
    std::optional<std::string> epoch{};
    std::optional<std::string> generation{};
    std::optional<std::vector<WorkspaceGroup>> groups{};
    std::optional<bool> held{};
    std::optional<std::uint64_t> lines_written_before_read{};
    std::optional<std::uint64_t> next{};
    std::optional<std::vector<Id>> order{};
    std::optional<std::string> page_tree_revision{};
    std::optional<std::uint64_t> pane_revision{};
    std::optional<std::string> registry_id{};
    std::optional<std::vector<Id>> removed{};
    std::optional<std::vector<std::vector<Id>>> renumbered{};
    std::optional<std::string> renumbered_h{};
    std::optional<std::uint64_t> seq{};
    std::optional<bool> since_stale{};
    std::optional<std::string> snapshot{};
    std::optional<bool> snapshot_expired{};
    std::optional<std::uint64_t> terminal_revision{};
    std::optional<bool> too_large{};
    std::optional<std::uint64_t> total{};
    std::optional<std::string> tree_revision{};
    std::optional<bool> unchanged{};
    std::optional<std::uint64_t> workspace_revision{};
    std::vector<Workspace> workspaces{};
    friend bool operator==(const Tree&, const Tree&) = default;
};

struct TreeChangedEvent {
    friend bool operator==(const TreeChangedEvent&, const TreeChangedEvent&) = default;
};

struct UndoLayoutRequest {
    std::optional<bool> confirm_close{};
    Id pane{};
    Field<std::uint64_t> revision{};
    friend bool operator==(const UndoLayoutRequest&, const UndoLayoutRequest&) = default;
};

struct UngroupScreenGroupRequest {
    std::string group{};
    friend bool operator==(const UngroupScreenGroupRequest&, const UngroupScreenGroupRequest&) = default;
};

struct UngroupTabGroupRequest {
    std::string group{};
    friend bool operator==(const UngroupTabGroupRequest&, const UngroupTabGroupRequest&) = default;
};

struct UngroupTabGroupResult {
    std::string group{};
    std::vector<Id> surfaces{};
    Json::Object additional_properties{};
    friend bool operator==(const UngroupTabGroupResult&, const UngroupTabGroupResult&) = default;
};

struct UnpinWorkspaceRequest {
    std::string session_id{};
    std::string workspace_key{};
    friend bool operator==(const UnpinWorkspaceRequest&, const UnpinWorkspaceRequest&) = default;
};

struct UnregisterBrowserProviderRequest {
    friend bool operator==(const UnregisterBrowserProviderRequest&, const UnregisterBrowserProviderRequest&) = default;
};

struct UnsaveScreenGroupRequest {
    std::string group{};
    friend bool operator==(const UnsaveScreenGroupRequest&, const UnsaveScreenGroupRequest&) = default;
};

struct UnsaveTabGroupRequest {
    std::string group{};
    friend bool operator==(const UnsaveTabGroupRequest&, const UnsaveTabGroupRequest&) = default;
};

struct UnsaveTabGroupResult {
    std::string group{};
    bool unsaved{};
    Json::Object additional_properties{};
    friend bool operator==(const UnsaveTabGroupResult&, const UnsaveTabGroupResult&) = default;
};

struct UpdateBookmarkRequest {
    std::string bookmark{};
    Field<std::string> favicon_key{};
    Field<std::string> icon{};
    Field<std::uint64_t> last_used_ms{};
    Field<std::string> mutation_id{};
    Field<std::string> origin{};
    Field<std::string> title{};
    Field<std::string> url{};
    friend bool operator==(const UpdateBookmarkRequest&, const UpdateBookmarkRequest&) = default;
};

struct UpdateBrowserProfileRequest {
    std::string browser_profile{};
    Field<std::string> color{};
    Field<std::string> icon{};
    Field<std::string> name{};
    Field<JsonValue> proxy{};
    friend bool operator==(const UpdateBrowserProfileRequest&, const UpdateBrowserProfileRequest&) = default;
};

struct UpdateFrontendBrowserTabRequest {
    Field<std::string> engine{};
    Field<std::string> favicon_url{};
    Field<std::string> owner{};
    Field<std::string> profile_id{};
    Id surface{};
    Field<std::string> title{};
    Field<std::string> url{};
    friend bool operator==(const UpdateFrontendBrowserTabRequest&, const UpdateFrontendBrowserTabRequest&) = default;
};

struct UpdatePersonalGroupRequest {
    Field<bool> collapsed{};
    Field<std::string> color{};
    std::string group{};
    Field<std::string> name{};
    Field<std::string> profile{};
    friend bool operator==(const UpdatePersonalGroupRequest&, const UpdatePersonalGroupRequest&) = default;
};

struct UpdateProfileRequest {
    Field<std::string> browser_profile_id{};
    Field<std::string> color{};
    Field<std::string> default_session_id{};
    Field<JsonValue> defaults{};
    Field<std::string> icon{};
    Field<std::string> name{};
    std::string profile{};
    Field<std::string> theme{};
    friend bool operator==(const UpdateProfileRequest&, const UpdateProfileRequest&) = default;
};

struct UpdateRemoteTerminalTabRequest {
    Field<std::string> session_name{};
    Field<std::string> snapshot{};
    Id surface{};
    Field<std::string> title{};
    friend bool operator==(const UpdateRemoteTerminalTabRequest&, const UpdateRemoteTerminalTabRequest&) = default;
};

struct UpdateScreenGroupRequest {
    Field<bool> collapsed{};
    Field<std::string> color{};
    std::string group{};
    Field<std::string> icon{};
    Field<std::string> name{};
    friend bool operator==(const UpdateScreenGroupRequest&, const UpdateScreenGroupRequest&) = default;
};

struct UpdateTabGroupRequest {
    Field<bool> collapsed{};
    Field<std::string> color{};
    std::string group{};
    Field<std::string> icon{};
    Field<std::string> name{};
    friend bool operator==(const UpdateTabGroupRequest&, const UpdateTabGroupRequest&) = default;
};

struct UpdateWorkspaceGroupRequest {
    Field<bool> collapsed{};
    Field<std::string> color{};
    std::string group{};
    Field<std::string> name{};
    friend bool operator==(const UpdateWorkspaceGroupRequest&, const UpdateWorkspaceGroupRequest&) = default;
};

struct UrlOpenClaimRequest {
    std::string request_id{};
    friend bool operator==(const UrlOpenClaimRequest&, const UrlOpenClaimRequest&) = default;
};

struct UrlOpenEvent {
    std::string request_id{};
    std::string terminal_id{};
    std::string url{};
    friend bool operator==(const UrlOpenEvent&, const UrlOpenEvent&) = default;
};

struct UrlOpenRequest {
    std::string terminal_id{};
    std::string url{};
    friend bool operator==(const UrlOpenRequest&, const UrlOpenRequest&) = default;
};

struct UrlOpenResultRequest {
    bool opened{};
    std::string request_id{};
    friend bool operator==(const UrlOpenResultRequest&, const UrlOpenResultRequest&) = default;
};

struct UrlOpenSubscribeRequest {
    std::vector<std::string> terminal_ids{};
    friend bool operator==(const UrlOpenSubscribeRequest&, const UrlOpenSubscribeRequest&) = default;
};

struct VaultEnvRequest {
    std::string access_token{};
    std::string action{};
    std::optional<JsonValue> params{};
    std::string platform_origin{};
    friend bool operator==(const VaultEnvRequest&, const VaultEnvRequest&) = default;
};

struct ViewportPaneWidthResult {
    float width{};
    friend bool operator==(const ViewportPaneWidthResult&, const ViewportPaneWidthResult&) = default;
};

struct VtStateEvent {
    std::optional<TerminalColors> colors{};
    std::uint16_t cols{};
    Base64 data{};
    std::optional<std::uint64_t> history_rows_omitted{};
    std::optional<std::uint64_t> history_rows_skipped{};
    std::optional<KittyGraphicsState> kitty_graphics_state{};
    std::optional<std::vector<KittyImageAlias>> kitty_image_aliases{};
    std::uint16_t rows{};
    Id surface{};
    friend bool operator==(const VtStateEvent&, const VtStateEvent&) = default;
};

struct VtStateRequest {
    Id surface{};
    friend bool operator==(const VtStateRequest&, const VtStateRequest&) = default;
};

struct VtStateResult {
    std::uint16_t cols{};
    Base64 data{};
    std::optional<KittyGraphicsState> kitty_graphics_state{};
    std::optional<std::vector<KittyImageAlias>> kitty_image_aliases{};
    std::uint16_t rows{};
    friend bool operator==(const VtStateResult&, const VtStateResult&) = default;
};

struct WaitForRequest {
    std::string pattern{};
    Id surface{};
    std::uint64_t timeout_ms{};
    friend bool operator==(const WaitForRequest&, const WaitForRequest&) = default;
};

struct WaitForResult {
    std::uint64_t elapsed_ms{};
    std::string text{};
    friend bool operator==(const WaitForResult&, const WaitForResult&) = default;
};

struct WindowTitleRequestedEvent {
    std::string title{};
    friend bool operator==(const WindowTitleRequestedEvent&, const WindowTitleRequestedEvent&) = default;
};

struct WorkspaceAddedEvent {
    Workspace entity{};
    std::string generation{};
    std::uint64_t index{};
    std::optional<std::string> mutation_id{};
    std::optional<std::string> origin{};
    std::string registry_id{};
    Id workspace{};
    std::uint64_t workspace_revision{};
    friend bool operator==(const WorkspaceAddedEvent&, const WorkspaceAddedEvent&) = default;
};

struct WorkspaceChangedEvent {
    Workspace entity{};
    std::string generation{};
    Field<std::uint64_t> index{};
    std::optional<std::string> mutation_id{};
    std::optional<std::string> origin{};
    std::string registry_id{};
    Id workspace{};
    std::uint64_t workspace_revision{};
    friend bool operator==(const WorkspaceChangedEvent&, const WorkspaceChangedEvent&) = default;
};

struct WorkspaceClosedEvent {
    Workspace entity{};
    std::string generation{};
    std::uint64_t index{};
    std::optional<std::string> mutation_id{};
    std::optional<std::string> origin{};
    std::string registry_id{};
    Id workspace{};
    std::uint64_t workspace_revision{};
    friend bool operator==(const WorkspaceClosedEvent&, const WorkspaceClosedEvent&) = default;
};

struct WorkspaceMovedEvent {
    Workspace entity{};
    std::string generation{};
    std::uint64_t index{};
    std::optional<std::string> mutation_id{};
    std::optional<std::string> origin{};
    std::string registry_id{};
    Id workspace{};
    std::uint64_t workspace_revision{};
    friend bool operator==(const WorkspaceMovedEvent&, const WorkspaceMovedEvent&) = default;
};

struct WorkspaceMutationResult {
    std::optional<bool> changed{};
    std::optional<std::vector<std::string>> closed_ids{};
    std::optional<JsonValue> first_tab{};
    std::string generation{};
    std::uint64_t index{};
    std::string key{};
    std::string registry_id{};
    bool replayed{};
    Id workspace{};
    std::uint64_t workspace_revision{};
    friend bool operator==(const WorkspaceMutationResult&, const WorkspaceMutationResult&) = default;
};

struct WorkspacePresentationChangedEvent {
    Workspace entity{};
    Id workspace{};
    friend bool operator==(const WorkspacePresentationChangedEvent&, const WorkspacePresentationChangedEvent&) = default;
};

struct WorkspaceRenamedEvent {
    Workspace entity{};
    std::string generation{};
    std::optional<std::string> mutation_id{};
    std::optional<std::string> origin{};
    std::string registry_id{};
    Id workspace{};
    std::uint64_t workspace_revision{};
    friend bool operator==(const WorkspaceRenamedEvent&, const WorkspaceRenamedEvent&) = default;
};

struct WsListenRequest {
    Field<std::string> allow_origin{};
    Field<std::vector<std::string>> allow_origins{};
    friend bool operator==(const WsListenRequest&, const WsListenRequest&) = default;
};

enum class ZoomPaneRequestMode {
    toggle,
    on,
    off,
};

struct ZoomPaneRequest {
    Field<ZoomPaneRequestMode> mode{};
    Field<Id> pane{};
    friend bool operator==(const ZoomPaneRequest&, const ZoomPaneRequest&) = default;
};

struct ZoomPaneResult {
    Id pane{};
    bool zoomed{};
    std::optional<Id> zoomed_pane{};
    friend bool operator==(const ZoomPaneResult&, const ZoomPaneResult&) = default;
};

template <>
struct Codec<ActivitySnapshot> {
    static Result<Json> encode(const ActivitySnapshot& value);
    static Result<ActivitySnapshot> decode(const Json& value);
};

template <>
struct Codec<ActivitySubscribeResult> {
    static Result<Json> encode(const ActivitySubscribeResult& value);
    static Result<ActivitySubscribeResult> decode(const Json& value);
};

template <>
struct Codec<AgentPresenceActivity> {
    static Result<Json> encode(const AgentPresenceActivity& value);
    static Result<AgentPresenceActivity> decode(const Json& value);
};

template <>
struct Codec<AgentRecord> {
    static Result<Json> encode(const AgentRecord& value);
    static Result<AgentRecord> decode(const Json& value);
};

template <>
struct Codec<AgentReportSource> {
    static Result<Json> encode(const AgentReportSource& value);
    static Result<AgentReportSource> decode(const Json& value);
};

template <>
struct Codec<AgentSessionSource> {
    static Result<Json> encode(const AgentSessionSource& value);
    static Result<AgentSessionSource> decode(const Json& value);
};

template <>
struct Codec<AgentSource> {
    static Result<Json> encode(const AgentSource& value);
    static Result<AgentSource> decode(const Json& value);
};

template <>
struct Codec<AgentState> {
    static Result<Json> encode(const AgentState& value);
    static Result<AgentState> decode(const Json& value);
};

template <>
struct Codec<AppliedPane> {
    static Result<Json> encode(const AppliedPane& value);
    static Result<AppliedPane> decode(const Json& value);
};

template <>
struct Codec<ApplyLayoutResult> {
    static Result<Json> encode(const ApplyLayoutResult& value);
    static Result<ApplyLayoutResult> decode(const Json& value);
};

template <>
struct Codec<AttachedViewOutcomeResult> {
    static Result<Json> encode(const AttachedViewOutcomeResult& value);
    static Result<AttachedViewOutcomeResult> decode(const Json& value);
};

template <>
struct Codec<AttachedViewResizeResult> {
    static Result<Json> encode(const AttachedViewResizeResult& value);
    static Result<AttachedViewResizeResult> decode(const Json& value);
};

template <>
struct Codec<Base64> {
    static Result<Json> encode(const Base64& value);
    static Result<Base64> decode(const Json& value);
};

template <>
struct Codec<Bookmark> {
    static Result<Json> encode(const Bookmark& value);
    static Result<Bookmark> decode(const Json& value);
};

template <>
struct Codec<BookmarkChangeResult> {
    static Result<Json> encode(const BookmarkChangeResult& value);
    static Result<BookmarkChangeResult> decode(const Json& value);
};

template <>
struct Codec<BookmarkImportNode> {
    static Result<Json> encode(const BookmarkImportNode& value);
    static Result<BookmarkImportNode> decode(const Json& value);
};

template <>
struct Codec<BrowserFrame> {
    static Result<Json> encode(const BrowserFrame& value);
    static Result<BrowserFrame> decode(const Json& value);
};

template <>
struct Codec<BrowserHostProviderResult> {
    static Result<Json> encode(const BrowserHostProviderResult& value);
    static Result<BrowserHostProviderResult> decode(const Json& value);
};

template <>
struct Codec<BrowserProviderAuthentication> {
    static Result<Json> encode(const BrowserProviderAuthentication& value);
    static Result<BrowserProviderAuthentication> decode(const Json& value);
};

template <>
struct Codec<BrowserProviderHosting> {
    static Result<Json> encode(const BrowserProviderHosting& value);
    static Result<BrowserProviderHosting> decode(const Json& value);
};

template <>
struct Codec<BrowserProviderSnapshot> {
    static Result<Json> encode(const BrowserProviderSnapshot& value);
    static Result<BrowserProviderSnapshot> decode(const Json& value);
};

template <>
struct Codec<BrowserProviderTarget> {
    static Result<Json> encode(const BrowserProviderTarget& value);
    static Result<BrowserProviderTarget> decode(const Json& value);
};

template <>
struct Codec<BrowserProviderUnregisterResult> {
    static Result<Json> encode(const BrowserProviderUnregisterResult& value);
    static Result<BrowserProviderUnregisterResult> decode(const Json& value);
};

template <>
struct Codec<CellPixelFailure> {
    static Result<Json> encode(const CellPixelFailure& value);
    static Result<CellPixelFailure> decode(const Json& value);
};

template <>
struct Codec<CellPixelResize> {
    static Result<Json> encode(const CellPixelResize& value);
    static Result<CellPixelResize> decode(const Json& value);
};

template <>
struct Codec<CellPixelSurface> {
    static Result<Json> encode(const CellPixelSurface& value);
    static Result<CellPixelSurface> decode(const Json& value);
};

template <>
struct Codec<ChiefWorkAgent> {
    static Result<Json> encode(const ChiefWorkAgent& value);
    static Result<ChiefWorkAgent> decode(const Json& value);
};

template <>
struct Codec<ChiefWorkTask> {
    static Result<Json> encode(const ChiefWorkTask& value);
    static Result<ChiefWorkTask> decode(const Json& value);
};

template <>
struct Codec<ClientInfo> {
    static Result<Json> encode(const ClientInfo& value);
    static Result<ClientInfo> decode(const Json& value);
};

template <>
struct Codec<ClientSize> {
    static Result<Json> encode(const ClientSize& value);
    static Result<ClientSize> decode(const Json& value);
};

template <>
struct Codec<ClientTransport> {
    static Result<Json> encode(const ClientTransport& value);
    static Result<ClientTransport> decode(const Json& value);
};

template <>
struct Codec<CloseReason> {
    static Result<Json> encode(const CloseReason& value);
    static Result<CloseReason> decode(const Json& value);
};

template <>
struct Codec<CloseSizingPolicy> {
    static Result<Json> encode(const CloseSizingPolicy& value);
    static Result<CloseSizingPolicy> decode(const Json& value);
};

template <>
struct Codec<CloseTerminalResult> {
    static Result<Json> encode(const CloseTerminalResult& value);
    static Result<CloseTerminalResult> decode(const Json& value);
};

template <>
struct Codec<CloudConversationPresenceParticipant> {
    static Result<Json> encode(const CloudConversationPresenceParticipant& value);
    static Result<CloudConversationPresenceParticipant> decode(const Json& value);
};

template <>
struct Codec<ColorHex> {
    static Result<Json> encode(const ColorHex& value);
    static Result<ColorHex> decode(const Json& value);
};

template <>
struct Codec<ColumnDock> {
    static Result<Json> encode(const ColumnDock& value);
    static Result<ColumnDock> decode(const Json& value);
};

template <>
struct Codec<ColumnDockEdge> {
    static Result<Json> encode(const ColumnDockEdge& value);
    static Result<ColumnDockEdge> decode(const Json& value);
};

template <>
struct Codec<ColumnDockMode> {
    static Result<Json> encode(const ColumnDockMode& value);
    static Result<ColumnDockMode> decode(const Json& value);
};

template <>
struct Codec<ColumnDockRole> {
    static Result<Json> encode(const ColumnDockRole& value);
    static Result<ColumnDockRole> decode(const Json& value);
};

template <>
struct Codec<ColumnMoveDirection> {
    static Result<Json> encode(const ColumnMoveDirection& value);
    static Result<ColumnMoveDirection> decode(const Json& value);
};

template <>
struct Codec<ColumnPin> {
    static Result<Json> encode(const ColumnPin& value);
    static Result<ColumnPin> decode(const Json& value);
};

template <>
struct Codec<ColumnSide> {
    static Result<Json> encode(const ColumnSide& value);
    static Result<ColumnSide> decode(const Json& value);
};

template <>
struct Codec<ConversationChange> {
    static Result<Json> encode(const ConversationChange& value);
    static Result<ConversationChange> decode(const Json& value);
};

template <>
struct Codec<ConversationImportMessage> {
    static Result<Json> encode(const ConversationImportMessage& value);
    static Result<ConversationImportMessage> decode(const Json& value);
};

template <>
struct Codec<ConversationMessage> {
    static Result<Json> encode(const ConversationMessage& value);
    static Result<ConversationMessage> decode(const Json& value);
};

template <>
struct Codec<ConversationPart> {
    static Result<Json> encode(const ConversationPart& value);
    static Result<ConversationPart> decode(const Json& value);
};

template <>
struct Codec<ConversationPartRef> {
    static Result<Json> encode(const ConversationPartRef& value);
    static Result<ConversationPartRef> decode(const Json& value);
};

template <>
struct Codec<ConversationParticipant> {
    static Result<Json> encode(const ConversationParticipant& value);
    static Result<ConversationParticipant> decode(const Json& value);
};

template <>
struct Codec<ConversationReaction> {
    static Result<Json> encode(const ConversationReaction& value);
    static Result<ConversationReaction> decode(const Json& value);
};

template <>
struct Codec<ConversationReactionKind> {
    static Result<Json> encode(const ConversationReactionKind& value);
    static Result<ConversationReactionKind> decode(const Json& value);
};

template <>
struct Codec<ConversationSearchHit> {
    static Result<Json> encode(const ConversationSearchHit& value);
    static Result<ConversationSearchHit> decode(const Json& value);
};

template <>
struct Codec<ConversationSummary> {
    static Result<Json> encode(const ConversationSummary& value);
    static Result<ConversationSummary> decode(const Json& value);
};

template <>
struct Codec<ConversationTabRecord> {
    static Result<Json> encode(const ConversationTabRecord& value);
    static Result<ConversationTabRecord> decode(const Json& value);
};

template <>
struct Codec<ConversationTabSplit> {
    static Result<Json> encode(const ConversationTabSplit& value);
    static Result<ConversationTabSplit> decode(const Json& value);
};

template <>
struct Codec<ConversationTextRun> {
    static Result<Json> encode(const ConversationTextRun& value);
    static Result<ConversationTextRun> decode(const Json& value);
};

template <>
struct Codec<ConversationThreadResolution> {
    static Result<Json> encode(const ConversationThreadResolution& value);
    static Result<ConversationThreadResolution> decode(const Json& value);
};

template <>
struct Codec<ConversationThreadState> {
    static Result<Json> encode(const ConversationThreadState& value);
    static Result<ConversationThreadState> decode(const Json& value);
};

template <>
struct Codec<ConversationThreadStatus> {
    static Result<Json> encode(const ConversationThreadStatus& value);
    static Result<ConversationThreadStatus> decode(const Json& value);
};

template <>
struct Codec<ConversationThreadSummary> {
    static Result<Json> encode(const ConversationThreadSummary& value);
    static Result<ConversationThreadSummary> decode(const Json& value);
};

template <>
struct Codec<CopyResult> {
    static Result<Json> encode(const CopyResult& value);
    static Result<CopyResult> decode(const Json& value);
};

template <>
struct Codec<CursorStyle> {
    static Result<Json> encode(const CursorStyle& value);
    static Result<CursorStyle> decode(const Json& value);
};

template <>
struct Codec<DeadPane> {
    static Result<Json> encode(const DeadPane& value);
    static Result<DeadPane> decode(const Json& value);
};

template <>
struct Codec<DeclarativeLayout> {
    static Result<Json> encode(const DeclarativeLayout& value);
    static Result<DeclarativeLayout> decode(const Json& value);
};

template <>
struct Codec<DetachClientTarget> {
    static Result<Json> encode(const DetachClientTarget& value);
    static Result<DetachClientTarget> decode(const Json& value);
};

template <>
struct Codec<DetachReason> {
    static Result<Json> encode(const DetachReason& value);
    static Result<DetachReason> decode(const Json& value);
};

template <>
struct Codec<EmptyResult> {
    static Result<Json> encode(const EmptyResult& value);
    static Result<EmptyResult> decode(const Json& value);
};

template <>
struct Codec<ExportLayoutResult> {
    static Result<Json> encode(const ExportLayoutResult& value);
    static Result<ExportLayoutResult> decode(const Json& value);
};

template <>
struct Codec<ExportedPane> {
    static Result<Json> encode(const ExportedPane& value);
    static Result<ExportedPane> decode(const Json& value);
};

template <>
struct Codec<FloatingPane> {
    static Result<Json> encode(const FloatingPane& value);
    static Result<FloatingPane> decode(const Json& value);
};

template <>
struct Codec<FocusDirectionResult> {
    static Result<Json> encode(const FocusDirectionResult& value);
    static Result<FocusDirectionResult> decode(const Json& value);
};

template <>
struct Codec<FrontendFocusTarget> {
    static Result<Json> encode(const FrontendFocusTarget& value);
    static Result<FrontendFocusTarget> decode(const Json& value);
};

template <>
struct Codec<FrontendJournalEvent> {
    static Result<Json> encode(const FrontendJournalEvent& value);
    static Result<FrontendJournalEvent> decode(const Json& value);
};

template <>
struct Codec<FrontendProjection> {
    static Result<Json> encode(const FrontendProjection& value);
    static Result<FrontendProjection> decode(const Json& value);
};

template <>
struct Codec<GetCellPixelsResult> {
    static Result<Json> encode(const GetCellPixelsResult& value);
    static Result<GetCellPixelsResult> decode(const Json& value);
};

template <>
struct Codec<GetHostSizePolicyResult> {
    static Result<Json> encode(const GetHostSizePolicyResult& value);
    static Result<GetHostSizePolicyResult> decode(const Json& value);
};

template <>
struct Codec<GetSizeStateResult> {
    static Result<Json> encode(const GetSizeStateResult& value);
    static Result<GetSizeStateResult> decode(const Json& value);
};

template <>
struct Codec<GuestUrlAcknowledgeResult> {
    static Result<Json> encode(const GuestUrlAcknowledgeResult& value);
    static Result<GuestUrlAcknowledgeResult> decode(const Json& value);
};

template <>
struct Codec<GuestUrlClaimResult> {
    static Result<Json> encode(const GuestUrlClaimResult& value);
    static Result<GuestUrlClaimResult> decode(const Json& value);
};

template <>
struct Codec<GuestUrlOpenResult> {
    static Result<Json> encode(const GuestUrlOpenResult& value);
    static Result<GuestUrlOpenResult> decode(const Json& value);
};

template <>
struct Codec<GuestUrlSubscribeResult> {
    static Result<Json> encode(const GuestUrlSubscribeResult& value);
    static Result<GuestUrlSubscribeResult> decode(const Json& value);
};

template <>
struct Codec<HistorySearchHit> {
    static Result<Json> encode(const HistorySearchHit& value);
    static Result<HistorySearchHit> decode(const Json& value);
};

template <>
struct Codec<HistorySearchRange> {
    static Result<Json> encode(const HistorySearchRange& value);
    static Result<HistorySearchRange> decode(const Json& value);
};

template <>
struct Codec<HomeChiefState> {
    static Result<Json> encode(const HomeChiefState& value);
    static Result<HomeChiefState> decode(const Json& value);
};

template <>
struct Codec<HomeInboxKind> {
    static Result<Json> encode(const HomeInboxKind& value);
    static Result<HomeInboxKind> decode(const Json& value);
};

template <>
struct Codec<HomeInboxRow> {
    static Result<Json> encode(const HomeInboxRow& value);
    static Result<HomeInboxRow> decode(const Json& value);
};

template <>
struct Codec<HostSizeMode> {
    static Result<Json> encode(const HostSizeMode& value);
    static Result<HostSizeMode> decode(const Json& value);
};

template <>
struct Codec<HostSizePolicy> {
    static Result<Json> encode(const HostSizePolicy& value);
    static Result<HostSizePolicy> decode(const Json& value);
};

template <>
struct Codec<HostSizePolicyRequest> {
    static Result<Json> encode(const HostSizePolicyRequest& value);
    static Result<HostSizePolicyRequest> decode(const Json& value);
};

template <>
struct Codec<Id> {
    static Result<Json> encode(const Id& value);
    static Result<Id> decode(const Json& value);
};

template <>
struct Codec<IdMapping> {
    static Result<Json> encode(const IdMapping& value);
    static Result<IdMapping> decode(const Json& value);
};

template <>
struct Codec<IdentifyRestore> {
    static Result<Json> encode(const IdentifyRestore& value);
    static Result<IdentifyRestore> decode(const Json& value);
};

template <>
struct Codec<IdentifyResult> {
    static Result<Json> encode(const IdentifyResult& value);
    static Result<IdentifyResult> decode(const Json& value);
};

template <>
struct Codec<IdsResult> {
    static Result<Json> encode(const IdsResult& value);
    static Result<IdsResult> decode(const Json& value);
};

template <>
struct Codec<JsonValue> {
    static Result<Json> encode(const JsonValue& value);
    static Result<JsonValue> decode(const Json& value);
};

template <>
struct Codec<KittyGraphicsState> {
    static Result<Json> encode(const KittyGraphicsState& value);
    static Result<KittyGraphicsState> decode(const Json& value);
};

template <>
struct Codec<KittyImageAlias> {
    static Result<Json> encode(const KittyImageAlias& value);
    static Result<KittyImageAlias> decode(const Json& value);
};

template <>
struct Codec<Layout> {
    static Result<Json> encode(const Layout& value);
    static Result<Layout> decode(const Json& value);
};

template <>
struct Codec<LayoutColumnNode> {
    static Result<Json> encode(const LayoutColumnNode& value);
    static Result<LayoutColumnNode> decode(const Json& value);
};

template <>
struct Codec<LayoutRowNode> {
    static Result<Json> encode(const LayoutRowNode& value);
    static Result<LayoutRowNode> decode(const Json& value);
};

template <>
struct Codec<LayoutSizePaneWidth> {
    static Result<Json> encode(const LayoutSizePaneWidth& value);
    static Result<LayoutSizePaneWidth> decode(const Json& value);
};

template <>
struct Codec<LayoutSizeSplitRatio> {
    static Result<Json> encode(const LayoutSizeSplitRatio& value);
    static Result<LayoutSizeSplitRatio> decode(const Json& value);
};

template <>
struct Codec<LayoutSizeValue> {
    static Result<Json> encode(const LayoutSizeValue& value);
    static Result<LayoutSizeValue> decode(const Json& value);
};

template <>
struct Codec<LayoutUndoConfirmationRequired> {
    static Result<Json> encode(const LayoutUndoConfirmationRequired& value);
    static Result<LayoutUndoConfirmationRequired> decode(const Json& value);
};

template <>
struct Codec<LayoutUndoResult> {
    static Result<Json> encode(const LayoutUndoResult& value);
    static Result<LayoutUndoResult> decode(const Json& value);
};

template <>
struct Codec<LayoutUndoUndone> {
    static Result<Json> encode(const LayoutUndoUndone& value);
    static Result<LayoutUndoUndone> decode(const Json& value);
};

template <>
struct Codec<ListAgentsResult> {
    static Result<Json> encode(const ListAgentsResult& value);
    static Result<ListAgentsResult> decode(const Json& value);
};

template <>
struct Codec<ListPersonalKnown> {
    static Result<Json> encode(const ListPersonalKnown& value);
    static Result<ListPersonalKnown> decode(const Json& value);
};

template <>
struct Codec<ListTerminalsResult> {
    static Result<Json> encode(const ListTerminalsResult& value);
    static Result<ListTerminalsResult> decode(const Json& value);
};

template <>
struct Codec<ListWorkspacesHave> {
    static Result<Json> encode(const ListWorkspacesHave& value);
    static Result<ListWorkspacesHave> decode(const Json& value);
};

template <>
struct Codec<ListWorkspacesKnown> {
    static Result<Json> encode(const ListWorkspacesKnown& value);
    static Result<ListWorkspacesKnown> decode(const Json& value);
};

template <>
struct Codec<ListWorkspacesSince> {
    static Result<Json> encode(const ListWorkspacesSince& value);
    static Result<ListWorkspacesSince> decode(const Json& value);
};

template <>
struct Codec<ListWorkspacesSnapshot> {
    static Result<Json> encode(const ListWorkspacesSnapshot& value);
    static Result<ListWorkspacesSnapshot> decode(const Json& value);
};

template <>
struct Codec<LivePane> {
    static Result<Json> encode(const LivePane& value);
    static Result<LivePane> decode(const Json& value);
};

template <>
struct Codec<MachineListeningTcpResult> {
    static Result<Json> encode(const MachineListeningTcpResult& value);
    static Result<MachineListeningTcpResult> decode(const Json& value);
};

template <>
struct Codec<MachinePlatform> {
    static Result<Json> encode(const MachinePlatform& value);
    static Result<MachinePlatform> decode(const Json& value);
};

template <>
struct Codec<MachineUsage> {
    static Result<Json> encode(const MachineUsage& value);
    static Result<MachineUsage> decode(const Json& value);
};

template <>
struct Codec<MachineUsageResult> {
    static Result<Json> encode(const MachineUsageResult& value);
    static Result<MachineUsageResult> decode(const Json& value);
};

template <>
struct Codec<MintTerminalRendererResult> {
    static Result<Json> encode(const MintTerminalRendererResult& value);
    static Result<MintTerminalRendererResult> decode(const Json& value);
};

template <>
struct Codec<MoveTerminalResult> {
    static Result<Json> encode(const MoveTerminalResult& value);
    static Result<MoveTerminalResult> decode(const Json& value);
};

template <>
struct Codec<NameSource> {
    static Result<Json> encode(const NameSource& value);
    static Result<NameSource> decode(const Json& value);
};

template <>
struct Codec<NewRowResult> {
    static Result<Json> encode(const NewRowResult& value);
    static Result<NewRowResult> decode(const Json& value);
};

template <>
struct Codec<NoteSizeActivityResult> {
    static Result<Json> encode(const NoteSizeActivityResult& value);
    static Result<NoteSizeActivityResult> decode(const Json& value);
};

template <>
struct Codec<NotificationLevel> {
    static Result<Json> encode(const NotificationLevel& value);
    static Result<NotificationLevel> decode(const Json& value);
};

template <>
struct Codec<NotificationMarker> {
    static Result<Json> encode(const NotificationMarker& value);
    static Result<NotificationMarker> decode(const Json& value);
};

template <>
struct Codec<NotificationSource> {
    static Result<Json> encode(const NotificationSource& value);
    static Result<NotificationSource> decode(const Json& value);
};

template <>
struct Codec<NotifyResult> {
    static Result<Json> encode(const NotifyResult& value);
    static Result<NotifyResult> decode(const Json& value);
};

template <>
struct Codec<Pane> {
    static Result<Json> encode(const Pane& value);
    static Result<Pane> decode(const Json& value);
};

template <>
struct Codec<PaneDirection> {
    static Result<Json> encode(const PaneDirection& value);
    static Result<PaneDirection> decode(const Json& value);
};

template <>
struct Codec<PaneKind> {
    static Result<Json> encode(const PaneKind& value);
    static Result<PaneKind> decode(const Json& value);
};

template <>
struct Codec<PaneNeighborResult> {
    static Result<Json> encode(const PaneNeighborResult& value);
    static Result<PaneNeighborResult> decode(const Json& value);
};

template <>
struct Codec<PaneRef> {
    static Result<Json> encode(const PaneRef& value);
    static Result<PaneRef> decode(const Json& value);
};

template <>
struct Codec<PaneSurfaceResult> {
    static Result<Json> encode(const PaneSurfaceResult& value);
    static Result<PaneSurfaceResult> decode(const Json& value);
};

template <>
struct Codec<PhoneLinkOfferResult> {
    static Result<Json> encode(const PhoneLinkOfferResult& value);
    static Result<PhoneLinkOfferResult> decode(const Json& value);
};

template <>
struct Codec<PingResult> {
    static Result<Json> encode(const PingResult& value);
    static Result<PingResult> decode(const Json& value);
};

template <>
struct Codec<ProcessInfoResult> {
    static Result<Json> encode(const ProcessInfoResult& value);
    static Result<ProcessInfoResult> decode(const Json& value);
};

template <>
struct Codec<ProgramResumeRecord> {
    static Result<Json> encode(const ProgramResumeRecord& value);
    static Result<ProgramResumeRecord> decode(const Json& value);
};

template <>
struct Codec<ProgramResumeRecordsResult> {
    static Result<Json> encode(const ProgramResumeRecordsResult& value);
    static Result<ProgramResumeRecordsResult> decode(const Json& value);
};

template <>
struct Codec<ProgramStatusState> {
    static Result<Json> encode(const ProgramStatusState& value);
    static Result<ProgramStatusState> decode(const Json& value);
};

template <>
struct Codec<ProviderWorkspaceMutationResult> {
    static Result<Json> encode(const ProviderWorkspaceMutationResult& value);
    static Result<ProviderWorkspaceMutationResult> decode(const Json& value);
};

template <>
struct Codec<ReadScreenResult> {
    static Result<Json> encode(const ReadScreenResult& value);
    static Result<ReadScreenResult> decode(const Json& value);
};

template <>
struct Codec<ReadScrollbackResult> {
    static Result<Json> encode(const ReadScrollbackResult& value);
    static Result<ReadScrollbackResult> decode(const Json& value);
};

template <>
struct Codec<ReattachViewResult> {
    static Result<Json> encode(const ReattachViewResult& value);
    static Result<ReattachViewResult> decode(const Json& value);
};

template <>
struct Codec<ReleaseWorkspaceNamesResult> {
    static Result<Json> encode(const ReleaseWorkspaceNamesResult& value);
    static Result<ReleaseWorkspaceNamesResult> decode(const Json& value);
};

template <>
struct Codec<RemoteHostAppPermissions> {
    static Result<Json> encode(const RemoteHostAppPermissions& value);
    static Result<RemoteHostAppPermissions> decode(const Json& value);
};

template <>
struct Codec<RemoteHostAppResult> {
    static Result<Json> encode(const RemoteHostAppResult& value);
    static Result<RemoteHostAppResult> decode(const Json& value);
};

template <>
struct Codec<RenderCursor> {
    static Result<Json> encode(const RenderCursor& value);
    static Result<RenderCursor> decode(const Json& value);
};

template <>
struct Codec<RenderGraphicFormat> {
    static Result<Json> encode(const RenderGraphicFormat& value);
    static Result<RenderGraphicFormat> decode(const Json& value);
};

template <>
struct Codec<RenderGraphicImage> {
    static Result<Json> encode(const RenderGraphicImage& value);
    static Result<RenderGraphicImage> decode(const Json& value);
};

template <>
struct Codec<RenderGraphicPlacement> {
    static Result<Json> encode(const RenderGraphicPlacement& value);
    static Result<RenderGraphicPlacement> decode(const Json& value);
};

template <>
struct Codec<RenderGraphics> {
    static Result<Json> encode(const RenderGraphics& value);
    static Result<RenderGraphics> decode(const Json& value);
};

template <>
struct Codec<RenderGraphicsDelta> {
    static Result<Json> encode(const RenderGraphicsDelta& value);
    static Result<RenderGraphicsDelta> decode(const Json& value);
};

template <>
struct Codec<RenderRow> {
    static Result<Json> encode(const RenderRow& value);
    static Result<RenderRow> decode(const Json& value);
};

template <>
struct Codec<RenderRun> {
    static Result<Json> encode(const RenderRun& value);
    static Result<RenderRun> decode(const Json& value);
};

template <>
struct Codec<RenderUnderline> {
    static Result<Json> encode(const RenderUnderline& value);
    static Result<RenderUnderline> decode(const Json& value);
};

template <>
struct Codec<ReportAgentResult> {
    static Result<Json> encode(const ReportAgentResult& value);
    static Result<ReportAgentResult> decode(const Json& value);
};

template <>
struct Codec<ResizeSurfaceResult> {
    static Result<Json> encode(const ResizeSurfaceResult& value);
    static Result<ResizeSurfaceResult> decode(const Json& value);
};

template <>
struct Codec<ResolveTerminalResult> {
    static Result<Json> encode(const ResolveTerminalResult& value);
    static Result<ResolveTerminalResult> decode(const Json& value);
};

template <>
struct Codec<ResourceSelectors> {
    static Result<Json> encode(const ResourceSelectors& value);
    static Result<ResourceSelectors> decode(const Json& value);
};

template <>
struct Codec<RowHeight> {
    static Result<Json> encode(const RowHeight& value);
    static Result<RowHeight> decode(const Json& value);
};

template <>
struct Codec<RowMarkerPoint> {
    static Result<Json> encode(const RowMarkerPoint& value);
    static Result<RowMarkerPoint> decode(const Json& value);
};

template <>
struct Codec<RunResult> {
    static Result<Json> encode(const RunResult& value);
    static Result<RunResult> decode(const Json& value);
};

template <>
struct Codec<SavedTabGroupMember> {
    static Result<Json> encode(const SavedTabGroupMember& value);
    static Result<SavedTabGroupMember> decode(const Json& value);
};

template <>
struct Codec<SavedTabGroupRecord> {
    static Result<Json> encode(const SavedTabGroupRecord& value);
    static Result<SavedTabGroupRecord> decode(const Json& value);
};

template <>
struct Codec<Screen> {
    static Result<Json> encode(const Screen& value);
    static Result<Screen> decode(const Json& value);
};

template <>
struct Codec<ScreenGroupRun> {
    static Result<Json> encode(const ScreenGroupRun& value);
    static Result<ScreenGroupRun> decode(const Json& value);
};

template <>
struct Codec<SelectionPane> {
    static Result<Json> encode(const SelectionPane& value);
    static Result<SelectionPane> decode(const Json& value);
};

template <>
struct Codec<SelectionScreen> {
    static Result<Json> encode(const SelectionScreen& value);
    static Result<SelectionScreen> decode(const Json& value);
};

template <>
struct Codec<SendExpectAgent> {
    static Result<Json> encode(const SendExpectAgent& value);
    static Result<SendExpectAgent> decode(const Json& value);
};

template <>
struct Codec<ServerStatsCommandConnections> {
    static Result<Json> encode(const ServerStatsCommandConnections& value);
    static Result<ServerStatsCommandConnections> decode(const Json& value);
};

template <>
struct Codec<ServerStatsCommandRow> {
    static Result<Json> encode(const ServerStatsCommandRow& value);
    static Result<ServerStatsCommandRow> decode(const Json& value);
};

template <>
struct Codec<ServerStatsCommands> {
    static Result<Json> encode(const ServerStatsCommands& value);
    static Result<ServerStatsCommands> decode(const Json& value);
};

template <>
struct Codec<ServerStatsConnections> {
    static Result<Json> encode(const ServerStatsConnections& value);
    static Result<ServerStatsConnections> decode(const Json& value);
};

template <>
struct Codec<ServerStatsDisk> {
    static Result<Json> encode(const ServerStatsDisk& value);
    static Result<ServerStatsDisk> decode(const Json& value);
};

template <>
struct Codec<ServerStatsDiskCheckpoints> {
    static Result<Json> encode(const ServerStatsDiskCheckpoints& value);
    static Result<ServerStatsDiskCheckpoints> decode(const Json& value);
};

template <>
struct Codec<ServerStatsDiskFile> {
    static Result<Json> encode(const ServerStatsDiskFile& value);
    static Result<ServerStatsDiskFile> decode(const Json& value);
};

template <>
struct Codec<ServerStatsDiskJournal> {
    static Result<Json> encode(const ServerStatsDiskJournal& value);
    static Result<ServerStatsDiskJournal> decode(const Json& value);
};

template <>
struct Codec<ServerStatsDiskJournalKind> {
    static Result<Json> encode(const ServerStatsDiskJournalKind& value);
    static Result<ServerStatsDiskJournalKind> decode(const Json& value);
};

template <>
struct Codec<ServerStatsDiskSegmentCodec> {
    static Result<Json> encode(const ServerStatsDiskSegmentCodec& value);
    static Result<ServerStatsDiskSegmentCodec> decode(const Json& value);
};

template <>
struct Codec<ServerStatsDiskSegmentKind> {
    static Result<Json> encode(const ServerStatsDiskSegmentKind& value);
    static Result<ServerStatsDiskSegmentKind> decode(const Json& value);
};

template <>
struct Codec<ServerStatsDiskSegments> {
    static Result<Json> encode(const ServerStatsDiskSegments& value);
    static Result<ServerStatsDiskSegments> decode(const Json& value);
};

template <>
struct Codec<ServerStatsHistogram> {
    static Result<Json> encode(const ServerStatsHistogram& value);
    static Result<ServerStatsHistogram> decode(const Json& value);
};

template <>
struct Codec<ServerStatsHookQueue> {
    static Result<Json> encode(const ServerStatsHookQueue& value);
    static Result<ServerStatsHookQueue> decode(const Json& value);
};

template <>
struct Codec<ServerStatsJournalFollower> {
    static Result<Json> encode(const ServerStatsJournalFollower& value);
    static Result<ServerStatsJournalFollower> decode(const Json& value);
};

template <>
struct Codec<ServerStatsJournalFollowers> {
    static Result<Json> encode(const ServerStatsJournalFollowers& value);
    static Result<ServerStatsJournalFollowers> decode(const Json& value);
};

template <>
struct Codec<ServerStatsJournalWriter> {
    static Result<Json> encode(const ServerStatsJournalWriter& value);
    static Result<ServerStatsJournalWriter> decode(const Json& value);
};

template <>
struct Codec<ServerStatsLockDetail> {
    static Result<Json> encode(const ServerStatsLockDetail& value);
    static Result<ServerStatsLockDetail> decode(const Json& value);
};

template <>
struct Codec<ServerStatsLockHolder> {
    static Result<Json> encode(const ServerStatsLockHolder& value);
    static Result<ServerStatsLockHolder> decode(const Json& value);
};

template <>
struct Codec<ServerStatsLockSite> {
    static Result<Json> encode(const ServerStatsLockSite& value);
    static Result<ServerStatsLockSite> decode(const Json& value);
};

template <>
struct Codec<ServerStatsLockSiteDetail> {
    static Result<Json> encode(const ServerStatsLockSiteDetail& value);
    static Result<ServerStatsLockSiteDetail> decode(const Json& value);
};

template <>
struct Codec<ServerStatsLockStall> {
    static Result<Json> encode(const ServerStatsLockStall& value);
    static Result<ServerStatsLockStall> decode(const Json& value);
};

template <>
struct Codec<ServerStatsLocks> {
    static Result<Json> encode(const ServerStatsLocks& value);
    static Result<ServerStatsLocks> decode(const Json& value);
};

template <>
struct Codec<ServerStatsRegistryLock> {
    static Result<Json> encode(const ServerStatsRegistryLock& value);
    static Result<ServerStatsRegistryLock> decode(const Json& value);
};

template <>
struct Codec<ServerStatsResourceProjection> {
    static Result<Json> encode(const ServerStatsResourceProjection& value);
    static Result<ServerStatsResourceProjection> decode(const Json& value);
};

template <>
struct Codec<ServerStatsResult> {
    static Result<Json> encode(const ServerStatsResult& value);
    static Result<ServerStatsResult> decode(const Json& value);
};

template <>
struct Codec<ServerStatsWritePath> {
    static Result<Json> encode(const ServerStatsWritePath& value);
    static Result<ServerStatsWritePath> decode(const Json& value);
};

template <>
struct Codec<ServerStatsWriterPhase> {
    static Result<Json> encode(const ServerStatsWriterPhase& value);
    static Result<ServerStatsWriterPhase> decode(const Json& value);
};

template <>
struct Codec<SetCellPixelsResult> {
    static Result<Json> encode(const SetCellPixelsResult& value);
    static Result<SetCellPixelsResult> decode(const Json& value);
};

template <>
struct Codec<SetClientInfoResult> {
    static Result<Json> encode(const SetClientInfoResult& value);
    static Result<SetClientInfoResult> decode(const Json& value);
};

template <>
struct Codec<SetHostSizePolicyResult> {
    static Result<Json> encode(const SetHostSizePolicyResult& value);
    static Result<SetHostSizePolicyResult> decode(const Json& value);
};

template <>
struct Codec<SetSizeCountsResult> {
    static Result<Json> encode(const SetSizeCountsResult& value);
    static Result<SetSizeCountsResult> decode(const Json& value);
};

template <>
struct Codec<SetSizePolicyResult> {
    static Result<Json> encode(const SetSizePolicyResult& value);
    static Result<SetSizePolicyResult> decode(const Json& value);
};

template <>
struct Codec<SetTerminalIdlePolicyResult> {
    static Result<Json> encode(const SetTerminalIdlePolicyResult& value);
    static Result<SetTerminalIdlePolicyResult> decode(const Json& value);
};

template <>
struct Codec<SetTerminalKeepResult> {
    static Result<Json> encode(const SetTerminalKeepResult& value);
    static Result<SetTerminalKeepResult> decode(const Json& value);
};

template <>
struct Codec<SetTerminalTailPinResult> {
    static Result<Json> encode(const SetTerminalTailPinResult& value);
    static Result<SetTerminalTailPinResult> decode(const Json& value);
};

template <>
struct Codec<ShownProgramStatus> {
    static Result<Json> encode(const ShownProgramStatus& value);
    static Result<ShownProgramStatus> decode(const Json& value);
};

template <>
struct Codec<ShutdownDaemonResult> {
    static Result<Json> encode(const ShutdownDaemonResult& value);
    static Result<ShutdownDaemonResult> decode(const Json& value);
};

template <>
struct Codec<SidebarPluginResult> {
    static Result<Json> encode(const SidebarPluginResult& value);
    static Result<SidebarPluginResult> decode(const Json& value);
};

template <>
struct Codec<Size> {
    static Result<Json> encode(const Size& value);
    static Result<Size> decode(const Json& value);
};

template <>
struct Codec<SizeDetachActor> {
    static Result<Json> encode(const SizeDetachActor& value);
    static Result<SizeDetachActor> decode(const Json& value);
};

template <>
struct Codec<SizeDeviceKind> {
    static Result<Json> encode(const SizeDeviceKind& value);
    static Result<SizeDeviceKind> decode(const Json& value);
};

template <>
struct Codec<SizeMode> {
    static Result<Json> encode(const SizeMode& value);
    static Result<SizeMode> decode(const Json& value);
};

template <>
struct Codec<SizeParticipant> {
    static Result<Json> encode(const SizeParticipant& value);
    static Result<SizeParticipant> decode(const Json& value);
};

template <>
struct Codec<SizePolicy> {
    static Result<Json> encode(const SizePolicy& value);
    static Result<SizePolicy> decode(const Json& value);
};

template <>
struct Codec<SizeReason> {
    static Result<Json> encode(const SizeReason& value);
    static Result<SizeReason> decode(const Json& value);
};

template <>
struct Codec<SizeState> {
    static Result<Json> encode(const SizeState& value);
    static Result<SizeState> decode(const Json& value);
};

template <>
struct Codec<SizingIdentity> {
    static Result<Json> encode(const SizingIdentity& value);
    static Result<SizingIdentity> decode(const Json& value);
};

template <>
struct Codec<SnapshotRequestHave> {
    static Result<Json> encode(const SnapshotRequestHave& value);
    static Result<SnapshotRequestHave> decode(const Json& value);
};

template <>
struct Codec<SnapshotRequestResult> {
    static Result<Json> encode(const SnapshotRequestResult& value);
    static Result<SnapshotRequestResult> decode(const Json& value);
};

template <>
struct Codec<SplitDirection> {
    static Result<Json> encode(const SplitDirection& value);
    static Result<SplitDirection> decode(const Json& value);
};

template <>
struct Codec<SplitRespawn> {
    static Result<Json> encode(const SplitRespawn& value);
    static Result<SplitRespawn> decode(const Json& value);
};

template <>
struct Codec<SplitSizingPolicy> {
    static Result<Json> encode(const SplitSizingPolicy& value);
    static Result<SplitSizingPolicy> decode(const Json& value);
};

template <>
struct Codec<SurfaceResult> {
    static Result<Json> encode(const SurfaceResult& value);
    static Result<SurfaceResult> decode(const Json& value);
};

template <>
struct Codec<Tab> {
    static Result<Json> encode(const Tab& value);
    static Result<Tab> decode(const Json& value);
};

template <>
struct Codec<TabAttention> {
    static Result<Json> encode(const TabAttention& value);
    static Result<TabAttention> decode(const Json& value);
};

template <>
struct Codec<TabGroupEndedTerminal> {
    static Result<Json> encode(const TabGroupEndedTerminal& value);
    static Result<TabGroupEndedTerminal> decode(const Json& value);
};

template <>
struct Codec<TabGroupOutcome> {
    static Result<Json> encode(const TabGroupOutcome& value);
    static Result<TabGroupOutcome> decode(const Json& value);
};

template <>
struct Codec<TabGroupRecord> {
    static Result<Json> encode(const TabGroupRecord& value);
    static Result<TabGroupRecord> decode(const Json& value);
};

template <>
struct Codec<TabGroupRun> {
    static Result<Json> encode(const TabGroupRun& value);
    static Result<TabGroupRun> decode(const Json& value);
};

template <>
struct Codec<TabPlace> {
    static Result<Json> encode(const TabPlace& value);
    static Result<TabPlace> decode(const Json& value);
};

template <>
struct Codec<TabRef> {
    static Result<Json> encode(const TabRef& value);
    static Result<TabRef> decode(const Json& value);
};

template <>
struct Codec<TerminalClipboardHost> {
    static Result<Json> encode(const TerminalClipboardHost& value);
    static Result<TerminalClipboardHost> decode(const Json& value);
};

template <>
struct Codec<TerminalClipboardHostKind> {
    static Result<Json> encode(const TerminalClipboardHostKind& value);
    static Result<TerminalClipboardHostKind> decode(const Json& value);
};

template <>
struct Codec<TerminalClipboardLocation> {
    static Result<Json> encode(const TerminalClipboardLocation& value);
    static Result<TerminalClipboardLocation> decode(const Json& value);
};

template <>
struct Codec<TerminalClipboardReplyResult> {
    static Result<Json> encode(const TerminalClipboardReplyResult& value);
    static Result<TerminalClipboardReplyResult> decode(const Json& value);
};

template <>
struct Codec<TerminalClipboardSubscribeResult> {
    static Result<Json> encode(const TerminalClipboardSubscribeResult& value);
    static Result<TerminalClipboardSubscribeResult> decode(const Json& value);
};

template <>
struct Codec<TerminalColorOverrides> {
    static Result<Json> encode(const TerminalColorOverrides& value);
    static Result<TerminalColorOverrides> decode(const Json& value);
};

template <>
struct Codec<TerminalColors> {
    static Result<Json> encode(const TerminalColors& value);
    static Result<TerminalColors> decode(const Json& value);
};

template <>
struct Codec<TerminalCommandContext> {
    static Result<Json> encode(const TerminalCommandContext& value);
    static Result<TerminalCommandContext> decode(const Json& value);
};

template <>
struct Codec<TerminalCommandContextIntent> {
    static Result<Json> encode(const TerminalCommandContextIntent& value);
    static Result<TerminalCommandContextIntent> decode(const Json& value);
};

template <>
struct Codec<TerminalCommandContextResult> {
    static Result<Json> encode(const TerminalCommandContextResult& value);
    static Result<TerminalCommandContextResult> decode(const Json& value);
};

template <>
struct Codec<TerminalCommandDeleteResult> {
    static Result<Json> encode(const TerminalCommandDeleteResult& value);
    static Result<TerminalCommandDeleteResult> decode(const Json& value);
};

template <>
struct Codec<TerminalCommandHistoryResult> {
    static Result<Json> encode(const TerminalCommandHistoryResult& value);
    static Result<TerminalCommandHistoryResult> decode(const Json& value);
};

template <>
struct Codec<TerminalCommandList> {
    static Result<Json> encode(const TerminalCommandList& value);
    static Result<TerminalCommandList> decode(const Json& value);
};

template <>
struct Codec<TerminalCommandRecord> {
    static Result<Json> encode(const TerminalCommandRecord& value);
    static Result<TerminalCommandRecord> decode(const Json& value);
};

template <>
struct Codec<TerminalEventsResult> {
    static Result<Json> encode(const TerminalEventsResult& value);
    static Result<TerminalEventsResult> decode(const Json& value);
};

template <>
struct Codec<TerminalExit> {
    static Result<Json> encode(const TerminalExit& value);
    static Result<TerminalExit> decode(const Json& value);
};

template <>
struct Codec<TerminalExitOutcome> {
    static Result<Json> encode(const TerminalExitOutcome& value);
    static Result<TerminalExitOutcome> decode(const Json& value);
};

template <>
struct Codec<TerminalHistoryPage> {
    static Result<Json> encode(const TerminalHistoryPage& value);
    static Result<TerminalHistoryPage> decode(const Json& value);
};

template <>
struct Codec<TerminalHistoryPagesResult> {
    static Result<Json> encode(const TerminalHistoryPagesResult& value);
    static Result<TerminalHistoryPagesResult> decode(const Json& value);
};

template <>
struct Codec<TerminalKey> {
    static Result<Json> encode(const TerminalKey& value);
    static Result<TerminalKey> decode(const Json& value);
};

template <>
struct Codec<TerminalKeyAction> {
    static Result<Json> encode(const TerminalKeyAction& value);
    static Result<TerminalKeyAction> decode(const Json& value);
};

template <>
struct Codec<TerminalKeyInput> {
    static Result<Json> encode(const TerminalKeyInput& value);
    static Result<TerminalKeyInput> decode(const Json& value);
};

template <>
struct Codec<TerminalLastCommand> {
    static Result<Json> encode(const TerminalLastCommand& value);
    static Result<TerminalLastCommand> decode(const Json& value);
};

template <>
struct Codec<TerminalLastCommandResult> {
    static Result<Json> encode(const TerminalLastCommandResult& value);
    static Result<TerminalLastCommandResult> decode(const Json& value);
};

template <>
struct Codec<TerminalLifecycle> {
    static Result<Json> encode(const TerminalLifecycle& value);
    static Result<TerminalLifecycle> decode(const Json& value);
};

template <>
struct Codec<TerminalModifiers> {
    static Result<Json> encode(const TerminalModifiers& value);
    static Result<TerminalModifiers> decode(const Json& value);
};

template <>
struct Codec<TerminalPlacement> {
    static Result<Json> encode(const TerminalPlacement& value);
    static Result<TerminalPlacement> decode(const Json& value);
};

template <>
struct Codec<TerminalPortsListener> {
    static Result<Json> encode(const TerminalPortsListener& value);
    static Result<TerminalPortsListener> decode(const Json& value);
};

template <>
struct Codec<TerminalPortsResult> {
    static Result<Json> encode(const TerminalPortsResult& value);
    static Result<TerminalPortsResult> decode(const Json& value);
};

template <>
struct Codec<TerminalReadRangeResult> {
    static Result<Json> encode(const TerminalReadRangeResult& value);
    static Result<TerminalReadRangeResult> decode(const Json& value);
};

template <>
struct Codec<TerminalRecord> {
    static Result<Json> encode(const TerminalRecord& value);
    static Result<TerminalRecord> decode(const Json& value);
};

template <>
struct Codec<TerminalRegistryEvent> {
    static Result<Json> encode(const TerminalRegistryEvent& value);
    static Result<TerminalRegistryEvent> decode(const Json& value);
};

template <>
struct Codec<TerminalResourceHost> {
    static Result<Json> encode(const TerminalResourceHost& value);
    static Result<TerminalResourceHost> decode(const Json& value);
};

template <>
struct Codec<TerminalResourceProcess> {
    static Result<Json> encode(const TerminalResourceProcess& value);
    static Result<TerminalResourceProcess> decode(const Json& value);
};

template <>
struct Codec<TerminalResources> {
    static Result<Json> encode(const TerminalResources& value);
    static Result<TerminalResources> decode(const Json& value);
};

template <>
struct Codec<TerminalResourcesResult> {
    static Result<Json> encode(const TerminalResourcesResult& value);
    static Result<TerminalResourcesResult> decode(const Json& value);
};

template <>
struct Codec<TerminalResumeCommandResult> {
    static Result<Json> encode(const TerminalResumeCommandResult& value);
    static Result<TerminalResumeCommandResult> decode(const Json& value);
};

template <>
struct Codec<Tree> {
    static Result<Json> encode(const Tree& value);
    static Result<Tree> decode(const Json& value);
};

template <>
struct Codec<ViewAttachmentOutcome> {
    static Result<Json> encode(const ViewAttachmentOutcome& value);
    static Result<ViewAttachmentOutcome> decode(const Json& value);
};

template <>
struct Codec<ViewportPaneWidthResult> {
    static Result<Json> encode(const ViewportPaneWidthResult& value);
    static Result<ViewportPaneWidthResult> decode(const Json& value);
};

template <>
struct Codec<ViewportSplitWidth> {
    static Result<Json> encode(const ViewportSplitWidth& value);
    static Result<ViewportSplitWidth> decode(const Json& value);
};

template <>
struct Codec<VtStateResult> {
    static Result<Json> encode(const VtStateResult& value);
    static Result<VtStateResult> decode(const Json& value);
};

template <>
struct Codec<WaitForResult> {
    static Result<Json> encode(const WaitForResult& value);
    static Result<WaitForResult> decode(const Json& value);
};

template <>
struct Codec<Workspace> {
    static Result<Json> encode(const Workspace& value);
    static Result<Workspace> decode(const Json& value);
};

template <>
struct Codec<WorkspaceFirstTab> {
    static Result<Json> encode(const WorkspaceFirstTab& value);
    static Result<WorkspaceFirstTab> decode(const Json& value);
};

template <>
struct Codec<WorkspaceGroup> {
    static Result<Json> encode(const WorkspaceGroup& value);
    static Result<WorkspaceGroup> decode(const Json& value);
};

template <>
struct Codec<WorkspaceMutationResult> {
    static Result<Json> encode(const WorkspaceMutationResult& value);
    static Result<WorkspaceMutationResult> decode(const Json& value);
};

template <>
struct Codec<ZoomPaneResult> {
    static Result<Json> encode(const ZoomPaneResult& value);
    static Result<ZoomPaneResult> decode(const Json& value);
};

template <>
struct Codec<AckTabNotificationsRequest> {
    static Result<Json> encode(const AckTabNotificationsRequest& value);
    static Result<AckTabNotificationsRequest> decode(const Json& value);
};

template <>
struct Codec<AddScreensToScreenGroupRequest> {
    static Result<Json> encode(const AddScreensToScreenGroupRequest& value);
    static Result<AddScreensToScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<AddTabsToTabGroupRequest> {
    static Result<Json> encode(const AddTabsToTabGroupRequest& value);
    static Result<AddTabsToTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<ApiDescribeRequest> {
    static Result<Json> encode(const ApiDescribeRequest& value);
    static Result<ApiDescribeRequest> decode(const Json& value);
};

template <>
struct Codec<ApiListRequest> {
    static Result<Json> encode(const ApiListRequest& value);
    static Result<ApiListRequest> decode(const Json& value);
};

template <>
struct Codec<ApiLlmsRequest> {
    static Result<Json> encode(const ApiLlmsRequest& value);
    static Result<ApiLlmsRequest> decode(const Json& value);
};

template <>
struct Codec<ApplyLayoutRequest> {
    static Result<Json> encode(const ApplyLayoutRequest& value);
    static Result<ApplyLayoutRequest> decode(const Json& value);
};

template <>
struct Codec<AttachSurfaceRequest> {
    static Result<Json> encode(const AttachSurfaceRequest& value);
    static Result<AttachSurfaceRequest> decode(const Json& value);
};

template <>
struct Codec<BindConversationTabSessionRequest> {
    static Result<Json> encode(const BindConversationTabSessionRequest& value);
    static Result<BindConversationTabSessionRequest> decode(const Json& value);
};

template <>
struct Codec<BindConversationTabSessionResult> {
    static Result<Json> encode(const BindConversationTabSessionResult& value);
    static Result<BindConversationTabSessionResult> decode(const Json& value);
};

template <>
struct Codec<BrowserActivateRequest> {
    static Result<Json> encode(const BrowserActivateRequest& value);
    static Result<BrowserActivateRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserBackRequest> {
    static Result<Json> encode(const BrowserBackRequest& value);
    static Result<BrowserBackRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserForwardRequest> {
    static Result<Json> encode(const BrowserForwardRequest& value);
    static Result<BrowserForwardRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserFramePresentedRequest> {
    static Result<Json> encode(const BrowserFramePresentedRequest& value);
    static Result<BrowserFramePresentedRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserHostProviderRequest> {
    static Result<Json> encode(const BrowserHostProviderRequest& value);
    static Result<BrowserHostProviderRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserInsertTextRequest> {
    static Result<Json> encode(const BrowserInsertTextRequest& value);
    static Result<BrowserInsertTextRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserKeyRequest> {
    static Result<Json> encode(const BrowserKeyRequest& value);
    static Result<BrowserKeyRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserKeyPressRequest> {
    static Result<Json> encode(const BrowserKeyPressRequest& value);
    static Result<BrowserKeyPressRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserMouseRequest> {
    static Result<Json> encode(const BrowserMouseRequest& value);
    static Result<BrowserMouseRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserMouseGuardedRequest> {
    static Result<Json> encode(const BrowserMouseGuardedRequest& value);
    static Result<BrowserMouseGuardedRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserNavigateRequest> {
    static Result<Json> encode(const BrowserNavigateRequest& value);
    static Result<BrowserNavigateRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserReloadRequest> {
    static Result<Json> encode(const BrowserReloadRequest& value);
    static Result<BrowserReloadRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserWheelRequest> {
    static Result<Json> encode(const BrowserWheelRequest& value);
    static Result<BrowserWheelRequest> decode(const Json& value);
};

template <>
struct Codec<BrowserWheelGuardedRequest> {
    static Result<Json> encode(const BrowserWheelGuardedRequest& value);
    static Result<BrowserWheelGuardedRequest> decode(const Json& value);
};

template <>
struct Codec<CancelCreatingInputRequest> {
    static Result<Json> encode(const CancelCreatingInputRequest& value);
    static Result<CancelCreatingInputRequest> decode(const Json& value);
};

template <>
struct Codec<CancelCreatingInputResult> {
    static Result<Json> encode(const CancelCreatingInputResult& value);
    static Result<CancelCreatingInputResult> decode(const Json& value);
};

template <>
struct Codec<ChiefInspectRequest> {
    static Result<Json> encode(const ChiefInspectRequest& value);
    static Result<ChiefInspectRequest> decode(const Json& value);
};

template <>
struct Codec<ChiefInspectResult> {
    static Result<Json> encode(const ChiefInspectResult& value);
    static Result<ChiefInspectResult> decode(const Json& value);
};

template <>
struct Codec<ChiefWorkRequest> {
    static Result<Json> encode(const ChiefWorkRequest& value);
    static Result<ChiefWorkRequest> decode(const Json& value);
};

template <>
struct Codec<ChiefWorkResult> {
    static Result<Json> encode(const ChiefWorkResult& value);
    static Result<ChiefWorkResult> decode(const Json& value);
};

template <>
struct Codec<ClearHistoryRequest> {
    static Result<Json> encode(const ClearHistoryRequest& value);
    static Result<ClearHistoryRequest> decode(const Json& value);
};

template <>
struct Codec<ClearWindowTitleRequest> {
    static Result<Json> encode(const ClearWindowTitleRequest& value);
    static Result<ClearWindowTitleRequest> decode(const Json& value);
};

template <>
struct Codec<ClientFocusRequest> {
    static Result<Json> encode(const ClientFocusRequest& value);
    static Result<ClientFocusRequest> decode(const Json& value);
};

template <>
struct Codec<ClientFocusResult> {
    static Result<Json> encode(const ClientFocusResult& value);
    static Result<ClientFocusResult> decode(const Json& value);
};

template <>
struct Codec<ClosePaneRequest> {
    static Result<Json> encode(const ClosePaneRequest& value);
    static Result<ClosePaneRequest> decode(const Json& value);
};

template <>
struct Codec<CloseProviderManagedWorkspaceRequest> {
    static Result<Json> encode(const CloseProviderManagedWorkspaceRequest& value);
    static Result<CloseProviderManagedWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<CloseScreenRequest> {
    static Result<Json> encode(const CloseScreenRequest& value);
    static Result<CloseScreenRequest> decode(const Json& value);
};

template <>
struct Codec<CloseScreenGroupRequest> {
    static Result<Json> encode(const CloseScreenGroupRequest& value);
    static Result<CloseScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<CloseSurfaceRequest> {
    static Result<Json> encode(const CloseSurfaceRequest& value);
    static Result<CloseSurfaceRequest> decode(const Json& value);
};

template <>
struct Codec<CloseTabGroupRequest> {
    static Result<Json> encode(const CloseTabGroupRequest& value);
    static Result<CloseTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<CloseTabGroupResult> {
    static Result<Json> encode(const CloseTabGroupResult& value);
    static Result<CloseTabGroupResult> decode(const Json& value);
};

template <>
struct Codec<CloseTabsRequest> {
    static Result<Json> encode(const CloseTabsRequest& value);
    static Result<CloseTabsRequest> decode(const Json& value);
};

template <>
struct Codec<CloseTerminalRequest> {
    static Result<Json> encode(const CloseTerminalRequest& value);
    static Result<CloseTerminalRequest> decode(const Json& value);
};

template <>
struct Codec<CloseWorkspaceRequest> {
    static Result<Json> encode(const CloseWorkspaceRequest& value);
    static Result<CloseWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<CloudAttachmentLinkRequest> {
    static Result<Json> encode(const CloudAttachmentLinkRequest& value);
    static Result<CloudAttachmentLinkRequest> decode(const Json& value);
};

template <>
struct Codec<CloudAttachmentLinkResult> {
    static Result<Json> encode(const CloudAttachmentLinkResult& value);
    static Result<CloudAttachmentLinkResult> decode(const Json& value);
};

template <>
struct Codec<CloudAttachmentReadRequest> {
    static Result<Json> encode(const CloudAttachmentReadRequest& value);
    static Result<CloudAttachmentReadRequest> decode(const Json& value);
};

template <>
struct Codec<CloudAttachmentReadResult> {
    static Result<Json> encode(const CloudAttachmentReadResult& value);
    static Result<CloudAttachmentReadResult> decode(const Json& value);
};

template <>
struct Codec<CloudAttachmentUploadRequest> {
    static Result<Json> encode(const CloudAttachmentUploadRequest& value);
    static Result<CloudAttachmentUploadRequest> decode(const Json& value);
};

template <>
struct Codec<CloudAttachmentUploadResult> {
    static Result<Json> encode(const CloudAttachmentUploadResult& value);
    static Result<CloudAttachmentUploadResult> decode(const Json& value);
};

template <>
struct Codec<CloudConversationHistoryRequest> {
    static Result<Json> encode(const CloudConversationHistoryRequest& value);
    static Result<CloudConversationHistoryRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationLiveRequest> {
    static Result<Json> encode(const CloudConversationLiveRequest& value);
    static Result<CloudConversationLiveRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationOpRequest> {
    static Result<Json> encode(const CloudConversationOpRequest& value);
    static Result<CloudConversationOpRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationPresenceRequest> {
    static Result<Json> encode(const CloudConversationPresenceRequest& value);
    static Result<CloudConversationPresenceRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationRunRequest> {
    static Result<Json> encode(const CloudConversationRunRequest& value);
    static Result<CloudConversationRunRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationRunsRequest> {
    static Result<Json> encode(const CloudConversationRunsRequest& value);
    static Result<CloudConversationRunsRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationSnapshotRequest> {
    static Result<Json> encode(const CloudConversationSnapshotRequest& value);
    static Result<CloudConversationSnapshotRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationSubscribeRequest> {
    static Result<Json> encode(const CloudConversationSubscribeRequest& value);
    static Result<CloudConversationSubscribeRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationThreadRequest> {
    static Result<Json> encode(const CloudConversationThreadRequest& value);
    static Result<CloudConversationThreadRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationTypingRequest> {
    static Result<Json> encode(const CloudConversationTypingRequest& value);
    static Result<CloudConversationTypingRequest> decode(const Json& value);
};

template <>
struct Codec<CloudConversationUnsubscribeRequest> {
    static Result<Json> encode(const CloudConversationUnsubscribeRequest& value);
    static Result<CloudConversationUnsubscribeRequest> decode(const Json& value);
};

template <>
struct Codec<CloudEnvironmentRequest> {
    static Result<Json> encode(const CloudEnvironmentRequest& value);
    static Result<CloudEnvironmentRequest> decode(const Json& value);
};

template <>
struct Codec<CloudHostReplicaClearRequest> {
    static Result<Json> encode(const CloudHostReplicaClearRequest& value);
    static Result<CloudHostReplicaClearRequest> decode(const Json& value);
};

template <>
struct Codec<CloudHostReplicaSetRequest> {
    static Result<Json> encode(const CloudHostReplicaSetRequest& value);
    static Result<CloudHostReplicaSetRequest> decode(const Json& value);
};

template <>
struct Codec<CloudHostReplicaStatusRequest> {
    static Result<Json> encode(const CloudHostReplicaStatusRequest& value);
    static Result<CloudHostReplicaStatusRequest> decode(const Json& value);
};

template <>
struct Codec<CloudInboxListRequest> {
    static Result<Json> encode(const CloudInboxListRequest& value);
    static Result<CloudInboxListRequest> decode(const Json& value);
};

template <>
struct Codec<CloudInboxOpRequest> {
    static Result<Json> encode(const CloudInboxOpRequest& value);
    static Result<CloudInboxOpRequest> decode(const Json& value);
};

template <>
struct Codec<CloudInboxSubscribeRequest> {
    static Result<Json> encode(const CloudInboxSubscribeRequest& value);
    static Result<CloudInboxSubscribeRequest> decode(const Json& value);
};

template <>
struct Codec<CloudInboxUnsubscribeRequest> {
    static Result<Json> encode(const CloudInboxUnsubscribeRequest& value);
    static Result<CloudInboxUnsubscribeRequest> decode(const Json& value);
};

template <>
struct Codec<CloudMuxAckRequest> {
    static Result<Json> encode(const CloudMuxAckRequest& value);
    static Result<CloudMuxAckRequest> decode(const Json& value);
};

template <>
struct Codec<CloudMuxSubscribeRequest> {
    static Result<Json> encode(const CloudMuxSubscribeRequest& value);
    static Result<CloudMuxSubscribeRequest> decode(const Json& value);
};

template <>
struct Codec<CloudMuxUnsubscribeRequest> {
    static Result<Json> encode(const CloudMuxUnsubscribeRequest& value);
    static Result<CloudMuxUnsubscribeRequest> decode(const Json& value);
};

template <>
struct Codec<CloudParticipantAvatarGetRequest> {
    static Result<Json> encode(const CloudParticipantAvatarGetRequest& value);
    static Result<CloudParticipantAvatarGetRequest> decode(const Json& value);
};

template <>
struct Codec<CloudRequestsListRequest> {
    static Result<Json> encode(const CloudRequestsListRequest& value);
    static Result<CloudRequestsListRequest> decode(const Json& value);
};

template <>
struct Codec<CloudSelfhostInfoRequest> {
    static Result<Json> encode(const CloudSelfhostInfoRequest& value);
    static Result<CloudSelfhostInfoRequest> decode(const Json& value);
};

template <>
struct Codec<CloudSessionClearRequest> {
    static Result<Json> encode(const CloudSessionClearRequest& value);
    static Result<CloudSessionClearRequest> decode(const Json& value);
};

template <>
struct Codec<CloudSessionSetRequest> {
    static Result<Json> encode(const CloudSessionSetRequest& value);
    static Result<CloudSessionSetRequest> decode(const Json& value);
};

template <>
struct Codec<CloudSessionStatusRequest> {
    static Result<Json> encode(const CloudSessionStatusRequest& value);
    static Result<CloudSessionStatusRequest> decode(const Json& value);
};

template <>
struct Codec<ComputerUseApprovalsRequest> {
    static Result<Json> encode(const ComputerUseApprovalsRequest& value);
    static Result<ComputerUseApprovalsRequest> decode(const Json& value);
};

template <>
struct Codec<ComputerUseConfigRequest> {
    static Result<Json> encode(const ComputerUseConfigRequest& value);
    static Result<ComputerUseConfigRequest> decode(const Json& value);
};

template <>
struct Codec<ComputerUseEndpointRequest> {
    static Result<Json> encode(const ComputerUseEndpointRequest& value);
    static Result<ComputerUseEndpointRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationAgentTokenRequest> {
    static Result<Json> encode(const ConversationAgentTokenRequest& value);
    static Result<ConversationAgentTokenRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationAgentTokenResult> {
    static Result<Json> encode(const ConversationAgentTokenResult& value);
    static Result<ConversationAgentTokenResult> decode(const Json& value);
};

template <>
struct Codec<ConversationAttachmentLinkRequest> {
    static Result<Json> encode(const ConversationAttachmentLinkRequest& value);
    static Result<ConversationAttachmentLinkRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationAttachmentLinkResult> {
    static Result<Json> encode(const ConversationAttachmentLinkResult& value);
    static Result<ConversationAttachmentLinkResult> decode(const Json& value);
};

template <>
struct Codec<ConversationAttachmentReadRequest> {
    static Result<Json> encode(const ConversationAttachmentReadRequest& value);
    static Result<ConversationAttachmentReadRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationAttachmentReadResult> {
    static Result<Json> encode(const ConversationAttachmentReadResult& value);
    static Result<ConversationAttachmentReadResult> decode(const Json& value);
};

template <>
struct Codec<ConversationAttachmentUploadRequest> {
    static Result<Json> encode(const ConversationAttachmentUploadRequest& value);
    static Result<ConversationAttachmentUploadRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationAttachmentUploadResult> {
    static Result<Json> encode(const ConversationAttachmentUploadResult& value);
    static Result<ConversationAttachmentUploadResult> decode(const Json& value);
};

template <>
struct Codec<ConversationBindRequest> {
    static Result<Json> encode(const ConversationBindRequest& value);
    static Result<ConversationBindRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationBindResult> {
    static Result<Json> encode(const ConversationBindResult& value);
    static Result<ConversationBindResult> decode(const Json& value);
};

template <>
struct Codec<ConversationCreateRequest> {
    static Result<Json> encode(const ConversationCreateRequest& value);
    static Result<ConversationCreateRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationCreateResult> {
    static Result<Json> encode(const ConversationCreateResult& value);
    static Result<ConversationCreateResult> decode(const Json& value);
};

template <>
struct Codec<ConversationDraftRequest> {
    static Result<Json> encode(const ConversationDraftRequest& value);
    static Result<ConversationDraftRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationDraftResult> {
    static Result<Json> encode(const ConversationDraftResult& value);
    static Result<ConversationDraftResult> decode(const Json& value);
};

template <>
struct Codec<ConversationHistoryRequest> {
    static Result<Json> encode(const ConversationHistoryRequest& value);
    static Result<ConversationHistoryRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationHistoryResult> {
    static Result<Json> encode(const ConversationHistoryResult& value);
    static Result<ConversationHistoryResult> decode(const Json& value);
};

template <>
struct Codec<ConversationImportRequest> {
    static Result<Json> encode(const ConversationImportRequest& value);
    static Result<ConversationImportRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationImportResult> {
    static Result<Json> encode(const ConversationImportResult& value);
    static Result<ConversationImportResult> decode(const Json& value);
};

template <>
struct Codec<ConversationInboxOpRequest> {
    static Result<Json> encode(const ConversationInboxOpRequest& value);
    static Result<ConversationInboxOpRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationInboxOpResult> {
    static Result<Json> encode(const ConversationInboxOpResult& value);
    static Result<ConversationInboxOpResult> decode(const Json& value);
};

template <>
struct Codec<ConversationLinkResolveRequest> {
    static Result<Json> encode(const ConversationLinkResolveRequest& value);
    static Result<ConversationLinkResolveRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationLinkResolveResult> {
    static Result<Json> encode(const ConversationLinkResolveResult& value);
    static Result<ConversationLinkResolveResult> decode(const Json& value);
};

template <>
struct Codec<ConversationListRequest> {
    static Result<Json> encode(const ConversationListRequest& value);
    static Result<ConversationListRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationListResult> {
    static Result<Json> encode(const ConversationListResult& value);
    static Result<ConversationListResult> decode(const Json& value);
};

template <>
struct Codec<ConversationLiveRequest> {
    static Result<Json> encode(const ConversationLiveRequest& value);
    static Result<ConversationLiveRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationLiveResult> {
    static Result<Json> encode(const ConversationLiveResult& value);
    static Result<ConversationLiveResult> decode(const Json& value);
};

template <>
struct Codec<ConversationLivePublishRequest> {
    static Result<Json> encode(const ConversationLivePublishRequest& value);
    static Result<ConversationLivePublishRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationOpRequest> {
    static Result<Json> encode(const ConversationOpRequest& value);
    static Result<ConversationOpRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationOpResult> {
    static Result<Json> encode(const ConversationOpResult& value);
    static Result<ConversationOpResult> decode(const Json& value);
};

template <>
struct Codec<ConversationRunRequest> {
    static Result<Json> encode(const ConversationRunRequest& value);
    static Result<ConversationRunRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationRunResult> {
    static Result<Json> encode(const ConversationRunResult& value);
    static Result<ConversationRunResult> decode(const Json& value);
};

template <>
struct Codec<ConversationRunAppendRequest> {
    static Result<Json> encode(const ConversationRunAppendRequest& value);
    static Result<ConversationRunAppendRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationRunAppendResult> {
    static Result<Json> encode(const ConversationRunAppendResult& value);
    static Result<ConversationRunAppendResult> decode(const Json& value);
};

template <>
struct Codec<ConversationRunsRequest> {
    static Result<Json> encode(const ConversationRunsRequest& value);
    static Result<ConversationRunsRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationRunsResult> {
    static Result<Json> encode(const ConversationRunsResult& value);
    static Result<ConversationRunsResult> decode(const Json& value);
};

template <>
struct Codec<ConversationScheduledListRequest> {
    static Result<Json> encode(const ConversationScheduledListRequest& value);
    static Result<ConversationScheduledListRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationScheduledListResult> {
    static Result<Json> encode(const ConversationScheduledListResult& value);
    static Result<ConversationScheduledListResult> decode(const Json& value);
};

template <>
struct Codec<ConversationScheduledOpRequest> {
    static Result<Json> encode(const ConversationScheduledOpRequest& value);
    static Result<ConversationScheduledOpRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationScheduledOpResult> {
    static Result<Json> encode(const ConversationScheduledOpResult& value);
    static Result<ConversationScheduledOpResult> decode(const Json& value);
};

template <>
struct Codec<ConversationSearchRequest> {
    static Result<Json> encode(const ConversationSearchRequest& value);
    static Result<ConversationSearchRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationSearchResult> {
    static Result<Json> encode(const ConversationSearchResult& value);
    static Result<ConversationSearchResult> decode(const Json& value);
};

template <>
struct Codec<ConversationSnapshotRequest> {
    static Result<Json> encode(const ConversationSnapshotRequest& value);
    static Result<ConversationSnapshotRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationSnapshotResult> {
    static Result<Json> encode(const ConversationSnapshotResult& value);
    static Result<ConversationSnapshotResult> decode(const Json& value);
};

template <>
struct Codec<ConversationThreadRequest> {
    static Result<Json> encode(const ConversationThreadRequest& value);
    static Result<ConversationThreadRequest> decode(const Json& value);
};

template <>
struct Codec<ConversationThreadResult> {
    static Result<Json> encode(const ConversationThreadResult& value);
    static Result<ConversationThreadResult> decode(const Json& value);
};

template <>
struct Codec<ConversationTypingRequest> {
    static Result<Json> encode(const ConversationTypingRequest& value);
    static Result<ConversationTypingRequest> decode(const Json& value);
};

template <>
struct Codec<CopyRequest> {
    static Result<Json> encode(const CopyRequest& value);
    static Result<CopyRequest> decode(const Json& value);
};

template <>
struct Codec<CreateBookmarkRequest> {
    static Result<Json> encode(const CreateBookmarkRequest& value);
    static Result<CreateBookmarkRequest> decode(const Json& value);
};

template <>
struct Codec<CreateBrowserProfileRequest> {
    static Result<Json> encode(const CreateBrowserProfileRequest& value);
    static Result<CreateBrowserProfileRequest> decode(const Json& value);
};

template <>
struct Codec<CreatePersonalGroupRequest> {
    static Result<Json> encode(const CreatePersonalGroupRequest& value);
    static Result<CreatePersonalGroupRequest> decode(const Json& value);
};

template <>
struct Codec<CreateProfileRequest> {
    static Result<Json> encode(const CreateProfileRequest& value);
    static Result<CreateProfileRequest> decode(const Json& value);
};

template <>
struct Codec<CreateScreenGroupRequest> {
    static Result<Json> encode(const CreateScreenGroupRequest& value);
    static Result<CreateScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<CreateSurfaceWithReceiptRequest> {
    static Result<Json> encode(const CreateSurfaceWithReceiptRequest& value);
    static Result<CreateSurfaceWithReceiptRequest> decode(const Json& value);
};

template <>
struct Codec<CreateTabGroupRequest> {
    static Result<Json> encode(const CreateTabGroupRequest& value);
    static Result<CreateTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<CreateTerminalRequest> {
    static Result<Json> encode(const CreateTerminalRequest& value);
    static Result<CreateTerminalRequest> decode(const Json& value);
};

template <>
struct Codec<CreateWorkspaceRequest> {
    static Result<Json> encode(const CreateWorkspaceRequest& value);
    static Result<CreateWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<CreateWorkspaceGroupRequest> {
    static Result<Json> encode(const CreateWorkspaceGroupRequest& value);
    static Result<CreateWorkspaceGroupRequest> decode(const Json& value);
};

template <>
struct Codec<DeleteBookmarkRequest> {
    static Result<Json> encode(const DeleteBookmarkRequest& value);
    static Result<DeleteBookmarkRequest> decode(const Json& value);
};

template <>
struct Codec<DeleteBookmarkResult> {
    static Result<Json> encode(const DeleteBookmarkResult& value);
    static Result<DeleteBookmarkResult> decode(const Json& value);
};

template <>
struct Codec<DeleteBrowserProfileRequest> {
    static Result<Json> encode(const DeleteBrowserProfileRequest& value);
    static Result<DeleteBrowserProfileRequest> decode(const Json& value);
};

template <>
struct Codec<DeletePersonalGroupRequest> {
    static Result<Json> encode(const DeletePersonalGroupRequest& value);
    static Result<DeletePersonalGroupRequest> decode(const Json& value);
};

template <>
struct Codec<DeleteProfileRequest> {
    static Result<Json> encode(const DeleteProfileRequest& value);
    static Result<DeleteProfileRequest> decode(const Json& value);
};

template <>
struct Codec<DeleteSavedScreenGroupRequest> {
    static Result<Json> encode(const DeleteSavedScreenGroupRequest& value);
    static Result<DeleteSavedScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<DeleteSavedTabGroupRequest> {
    static Result<Json> encode(const DeleteSavedTabGroupRequest& value);
    static Result<DeleteSavedTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<DeleteSavedTabGroupResult> {
    static Result<Json> encode(const DeleteSavedTabGroupResult& value);
    static Result<DeleteSavedTabGroupResult> decode(const Json& value);
};

template <>
struct Codec<DeleteTerminalCommandsRequest> {
    static Result<Json> encode(const DeleteTerminalCommandsRequest& value);
    static Result<DeleteTerminalCommandsRequest> decode(const Json& value);
};

template <>
struct Codec<DeleteWorkspaceGroupRequest> {
    static Result<Json> encode(const DeleteWorkspaceGroupRequest& value);
    static Result<DeleteWorkspaceGroupRequest> decode(const Json& value);
};

template <>
struct Codec<DescribeApiRequest> {
    static Result<Json> encode(const DescribeApiRequest& value);
    static Result<DescribeApiRequest> decode(const Json& value);
};

template <>
struct Codec<DetachAttachedViewRequest> {
    static Result<Json> encode(const DetachAttachedViewRequest& value);
    static Result<DetachAttachedViewRequest> decode(const Json& value);
};

template <>
struct Codec<DetachClientRequest> {
    static Result<Json> encode(const DetachClientRequest& value);
    static Result<DetachClientRequest> decode(const Json& value);
};

template <>
struct Codec<DeviceSetupRequest> {
    static Result<Json> encode(const DeviceSetupRequest& value);
    static Result<DeviceSetupRequest> decode(const Json& value);
};

template <>
struct Codec<ExportLayoutRequest> {
    static Result<Json> encode(const ExportLayoutRequest& value);
    static Result<ExportLayoutRequest> decode(const Json& value);
};

template <>
struct Codec<FeedLocalHandoffAbortRequest> {
    static Result<Json> encode(const FeedLocalHandoffAbortRequest& value);
    static Result<FeedLocalHandoffAbortRequest> decode(const Json& value);
};

template <>
struct Codec<FeedLocalHandoffBeginRequest> {
    static Result<Json> encode(const FeedLocalHandoffBeginRequest& value);
    static Result<FeedLocalHandoffBeginRequest> decode(const Json& value);
};

template <>
struct Codec<FeedLocalHandoffDoneRequest> {
    static Result<Json> encode(const FeedLocalHandoffDoneRequest& value);
    static Result<FeedLocalHandoffDoneRequest> decode(const Json& value);
};

template <>
struct Codec<FeedLocalListRequest> {
    static Result<Json> encode(const FeedLocalListRequest& value);
    static Result<FeedLocalListRequest> decode(const Json& value);
};

template <>
struct Codec<FeedLocalReadRequest> {
    static Result<Json> encode(const FeedLocalReadRequest& value);
    static Result<FeedLocalReadRequest> decode(const Json& value);
};

template <>
struct Codec<FloatPaneRequest> {
    static Result<Json> encode(const FloatPaneRequest& value);
    static Result<FloatPaneRequest> decode(const Json& value);
};

template <>
struct Codec<FlushLaunchSnapshotRequest> {
    static Result<Json> encode(const FlushLaunchSnapshotRequest& value);
    static Result<FlushLaunchSnapshotRequest> decode(const Json& value);
};

template <>
struct Codec<FlushLaunchSnapshotResult> {
    static Result<Json> encode(const FlushLaunchSnapshotResult& value);
    static Result<FlushLaunchSnapshotResult> decode(const Json& value);
};

template <>
struct Codec<FocusDirectionRequest> {
    static Result<Json> encode(const FocusDirectionRequest& value);
    static Result<FocusDirectionRequest> decode(const Json& value);
};

template <>
struct Codec<FocusPaneRequest> {
    static Result<Json> encode(const FocusPaneRequest& value);
    static Result<FocusPaneRequest> decode(const Json& value);
};

template <>
struct Codec<ForgetSessionRequest> {
    static Result<Json> encode(const ForgetSessionRequest& value);
    static Result<ForgetSessionRequest> decode(const Json& value);
};

template <>
struct Codec<GetBlobRequest> {
    static Result<Json> encode(const GetBlobRequest& value);
    static Result<GetBlobRequest> decode(const Json& value);
};

template <>
struct Codec<GetBrowserProviderRequest> {
    static Result<Json> encode(const GetBrowserProviderRequest& value);
    static Result<GetBrowserProviderRequest> decode(const Json& value);
};

template <>
struct Codec<GetCellPixelsRequest> {
    static Result<Json> encode(const GetCellPixelsRequest& value);
    static Result<GetCellPixelsRequest> decode(const Json& value);
};

template <>
struct Codec<GetFrontendBrowserHistoryRequest> {
    static Result<Json> encode(const GetFrontendBrowserHistoryRequest& value);
    static Result<GetFrontendBrowserHistoryRequest> decode(const Json& value);
};

template <>
struct Codec<GetFrontendProjectionRequest> {
    static Result<Json> encode(const GetFrontendProjectionRequest& value);
    static Result<GetFrontendProjectionRequest> decode(const Json& value);
};

template <>
struct Codec<GetHostSizePolicyRequest> {
    static Result<Json> encode(const GetHostSizePolicyRequest& value);
    static Result<GetHostSizePolicyRequest> decode(const Json& value);
};

template <>
struct Codec<GetSizeStateRequest> {
    static Result<Json> encode(const GetSizeStateRequest& value);
    static Result<GetSizeStateRequest> decode(const Json& value);
};

template <>
struct Codec<HistorySearchRequest> {
    static Result<Json> encode(const HistorySearchRequest& value);
    static Result<HistorySearchRequest> decode(const Json& value);
};

template <>
struct Codec<HistorySearchResult> {
    static Result<Json> encode(const HistorySearchResult& value);
    static Result<HistorySearchResult> decode(const Json& value);
};

template <>
struct Codec<HomeInboxRequest> {
    static Result<Json> encode(const HomeInboxRequest& value);
    static Result<HomeInboxRequest> decode(const Json& value);
};

template <>
struct Codec<HomeInboxResult> {
    static Result<Json> encode(const HomeInboxResult& value);
    static Result<HomeInboxResult> decode(const Json& value);
};

template <>
struct Codec<IdentifyRequest> {
    static Result<Json> encode(const IdentifyRequest& value);
    static Result<IdentifyRequest> decode(const Json& value);
};

template <>
struct Codec<IdsRequest> {
    static Result<Json> encode(const IdsRequest& value);
    static Result<IdsRequest> decode(const Json& value);
};

template <>
struct Codec<ImportBookmarksRequest> {
    static Result<Json> encode(const ImportBookmarksRequest& value);
    static Result<ImportBookmarksRequest> decode(const Json& value);
};

template <>
struct Codec<ImportBookmarksResult> {
    static Result<Json> encode(const ImportBookmarksResult& value);
    static Result<ImportBookmarksResult> decode(const Json& value);
};

template <>
struct Codec<ImportSessionOrganizationRequest> {
    static Result<Json> encode(const ImportSessionOrganizationRequest& value);
    static Result<ImportSessionOrganizationRequest> decode(const Json& value);
};

template <>
struct Codec<JournalFrontendEventRequest> {
    static Result<Json> encode(const JournalFrontendEventRequest& value);
    static Result<JournalFrontendEventRequest> decode(const Json& value);
};

template <>
struct Codec<JournalFrontendEventResult> {
    static Result<Json> encode(const JournalFrontendEventResult& value);
    static Result<JournalFrontendEventResult> decode(const Json& value);
};

template <>
struct Codec<ListAgentsRequest> {
    static Result<Json> encode(const ListAgentsRequest& value);
    static Result<ListAgentsRequest> decode(const Json& value);
};

template <>
struct Codec<ListBookmarksRequest> {
    static Result<Json> encode(const ListBookmarksRequest& value);
    static Result<ListBookmarksRequest> decode(const Json& value);
};

template <>
struct Codec<ListBookmarksResult> {
    static Result<Json> encode(const ListBookmarksResult& value);
    static Result<ListBookmarksResult> decode(const Json& value);
};

template <>
struct Codec<ListClientsRequest> {
    static Result<Json> encode(const ListClientsRequest& value);
    static Result<ListClientsRequest> decode(const Json& value);
};

template <>
struct Codec<ListClientsResult> {
    static Result<Json> encode(const ListClientsResult& value);
    static Result<ListClientsResult> decode(const Json& value);
};

template <>
struct Codec<ListNotificationsRequest> {
    static Result<Json> encode(const ListNotificationsRequest& value);
    static Result<ListNotificationsRequest> decode(const Json& value);
};

template <>
struct Codec<ListPersonalRequest> {
    static Result<Json> encode(const ListPersonalRequest& value);
    static Result<ListPersonalRequest> decode(const Json& value);
};

template <>
struct Codec<ListSavedScreenGroupsRequest> {
    static Result<Json> encode(const ListSavedScreenGroupsRequest& value);
    static Result<ListSavedScreenGroupsRequest> decode(const Json& value);
};

template <>
struct Codec<ListSavedTabGroupsRequest> {
    static Result<Json> encode(const ListSavedTabGroupsRequest& value);
    static Result<ListSavedTabGroupsRequest> decode(const Json& value);
};

template <>
struct Codec<ListSavedTabGroupsResult> {
    static Result<Json> encode(const ListSavedTabGroupsResult& value);
    static Result<ListSavedTabGroupsResult> decode(const Json& value);
};

template <>
struct Codec<ListTabGroupsRequest> {
    static Result<Json> encode(const ListTabGroupsRequest& value);
    static Result<ListTabGroupsRequest> decode(const Json& value);
};

template <>
struct Codec<ListTabGroupsResult> {
    static Result<Json> encode(const ListTabGroupsResult& value);
    static Result<ListTabGroupsResult> decode(const Json& value);
};

template <>
struct Codec<ListTerminalCommandsRequest> {
    static Result<Json> encode(const ListTerminalCommandsRequest& value);
    static Result<ListTerminalCommandsRequest> decode(const Json& value);
};

template <>
struct Codec<ListTerminalsRequest> {
    static Result<Json> encode(const ListTerminalsRequest& value);
    static Result<ListTerminalsRequest> decode(const Json& value);
};

template <>
struct Codec<ListWorkspaceGroupsRequest> {
    static Result<Json> encode(const ListWorkspaceGroupsRequest& value);
    static Result<ListWorkspaceGroupsRequest> decode(const Json& value);
};

template <>
struct Codec<ListWorkspacesRequest> {
    static Result<Json> encode(const ListWorkspacesRequest& value);
    static Result<ListWorkspacesRequest> decode(const Json& value);
};

template <>
struct Codec<LiveAutoRequest> {
    static Result<Json> encode(const LiveAutoRequest& value);
    static Result<LiveAutoRequest> decode(const Json& value);
};

template <>
struct Codec<MachineListeningTcpRequest> {
    static Result<Json> encode(const MachineListeningTcpRequest& value);
    static Result<MachineListeningTcpRequest> decode(const Json& value);
};

template <>
struct Codec<MachineUsageRequest> {
    static Result<Json> encode(const MachineUsageRequest& value);
    static Result<MachineUsageRequest> decode(const Json& value);
};

template <>
struct Codec<MarkWorkspacesProviderManagedRequest> {
    static Result<Json> encode(const MarkWorkspacesProviderManagedRequest& value);
    static Result<MarkWorkspacesProviderManagedRequest> decode(const Json& value);
};

template <>
struct Codec<MintTerminalRendererRequest> {
    static Result<Json> encode(const MintTerminalRendererRequest& value);
    static Result<MintTerminalRendererRequest> decode(const Json& value);
};

template <>
struct Codec<MintTerminalRendererByTerminalRequest> {
    static Result<Json> encode(const MintTerminalRendererByTerminalRequest& value);
    static Result<MintTerminalRendererByTerminalRequest> decode(const Json& value);
};

template <>
struct Codec<MoveBookmarkRequest> {
    static Result<Json> encode(const MoveBookmarkRequest& value);
    static Result<MoveBookmarkRequest> decode(const Json& value);
};

template <>
struct Codec<MoveBrowserProfileRequest> {
    static Result<Json> encode(const MoveBrowserProfileRequest& value);
    static Result<MoveBrowserProfileRequest> decode(const Json& value);
};

template <>
struct Codec<MoveColumnRequest> {
    static Result<Json> encode(const MoveColumnRequest& value);
    static Result<MoveColumnRequest> decode(const Json& value);
};

template <>
struct Codec<MovePersonalGroupRequest> {
    static Result<Json> encode(const MovePersonalGroupRequest& value);
    static Result<MovePersonalGroupRequest> decode(const Json& value);
};

template <>
struct Codec<MoveProfileRequest> {
    static Result<Json> encode(const MoveProfileRequest& value);
    static Result<MoveProfileRequest> decode(const Json& value);
};

template <>
struct Codec<MoveScreenRequest> {
    static Result<Json> encode(const MoveScreenRequest& value);
    static Result<MoveScreenRequest> decode(const Json& value);
};

template <>
struct Codec<MoveScreenGroupRequest> {
    static Result<Json> encode(const MoveScreenGroupRequest& value);
    static Result<MoveScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTabRequest> {
    static Result<Json> encode(const MoveTabRequest& value);
    static Result<MoveTabRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTabGroupRequest> {
    static Result<Json> encode(const MoveTabGroupRequest& value);
    static Result<MoveTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTabGroupToColumnRequest> {
    static Result<Json> encode(const MoveTabGroupToColumnRequest& value);
    static Result<MoveTabGroupToColumnRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTabGroupToNewWorkspaceRequest> {
    static Result<Json> encode(const MoveTabGroupToNewWorkspaceRequest& value);
    static Result<MoveTabGroupToNewWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTabGroupToSplitRequest> {
    static Result<Json> encode(const MoveTabGroupToSplitRequest& value);
    static Result<MoveTabGroupToSplitRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTabToColumnRequest> {
    static Result<Json> encode(const MoveTabToColumnRequest& value);
    static Result<MoveTabToColumnRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTabToNewWorkspaceRequest> {
    static Result<Json> encode(const MoveTabToNewWorkspaceRequest& value);
    static Result<MoveTabToNewWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTabToSplitRequest> {
    static Result<Json> encode(const MoveTabToSplitRequest& value);
    static Result<MoveTabToSplitRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTabToWorkspaceRequest> {
    static Result<Json> encode(const MoveTabToWorkspaceRequest& value);
    static Result<MoveTabToWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<MoveTerminalRequest> {
    static Result<Json> encode(const MoveTerminalRequest& value);
    static Result<MoveTerminalRequest> decode(const Json& value);
};

template <>
struct Codec<MoveWorkspaceRequest> {
    static Result<Json> encode(const MoveWorkspaceRequest& value);
    static Result<MoveWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<MoveWorkspaceGroupRequest> {
    static Result<Json> encode(const MoveWorkspaceGroupRequest& value);
    static Result<MoveWorkspaceGroupRequest> decode(const Json& value);
};

template <>
struct Codec<MoveWorkspaceToGroupRequest> {
    static Result<Json> encode(const MoveWorkspaceToGroupRequest& value);
    static Result<MoveWorkspaceToGroupRequest> decode(const Json& value);
};

template <>
struct Codec<NewBrowserTabRequest> {
    static Result<Json> encode(const NewBrowserTabRequest& value);
    static Result<NewBrowserTabRequest> decode(const Json& value);
};

template <>
struct Codec<NewConversationTabRequest> {
    static Result<Json> encode(const NewConversationTabRequest& value);
    static Result<NewConversationTabRequest> decode(const Json& value);
};

template <>
struct Codec<NewConversationTabResult> {
    static Result<Json> encode(const NewConversationTabResult& value);
    static Result<NewConversationTabResult> decode(const Json& value);
};

template <>
struct Codec<NewFrontendBrowserTabRequest> {
    static Result<Json> encode(const NewFrontendBrowserTabRequest& value);
    static Result<NewFrontendBrowserTabRequest> decode(const Json& value);
};

template <>
struct Codec<NewPaneRequest> {
    static Result<Json> encode(const NewPaneRequest& value);
    static Result<NewPaneRequest> decode(const Json& value);
};

template <>
struct Codec<NewPaneRightRequest> {
    static Result<Json> encode(const NewPaneRightRequest& value);
    static Result<NewPaneRightRequest> decode(const Json& value);
};

template <>
struct Codec<NewRemoteTerminalTabRequest> {
    static Result<Json> encode(const NewRemoteTerminalTabRequest& value);
    static Result<NewRemoteTerminalTabRequest> decode(const Json& value);
};

template <>
struct Codec<NewRowRequest> {
    static Result<Json> encode(const NewRowRequest& value);
    static Result<NewRowRequest> decode(const Json& value);
};

template <>
struct Codec<NewScreenRequest> {
    static Result<Json> encode(const NewScreenRequest& value);
    static Result<NewScreenRequest> decode(const Json& value);
};

template <>
struct Codec<NewTabRequest> {
    static Result<Json> encode(const NewTabRequest& value);
    static Result<NewTabRequest> decode(const Json& value);
};

template <>
struct Codec<NewWorkspaceRequest> {
    static Result<Json> encode(const NewWorkspaceRequest& value);
    static Result<NewWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<NoteSizeActivityRequest> {
    static Result<Json> encode(const NoteSizeActivityRequest& value);
    static Result<NoteSizeActivityRequest> decode(const Json& value);
};

template <>
struct Codec<NotifyRequest> {
    static Result<Json> encode(const NotifyRequest& value);
    static Result<NotifyRequest> decode(const Json& value);
};

template <>
struct Codec<OfferLinkToPhoneRequest> {
    static Result<Json> encode(const OfferLinkToPhoneRequest& value);
    static Result<OfferLinkToPhoneRequest> decode(const Json& value);
};

template <>
struct Codec<PageCredentialRequest> {
    static Result<Json> encode(const PageCredentialRequest& value);
    static Result<PageCredentialRequest> decode(const Json& value);
};

template <>
struct Codec<PairingResponseRequest> {
    static Result<Json> encode(const PairingResponseRequest& value);
    static Result<PairingResponseRequest> decode(const Json& value);
};

template <>
struct Codec<PaneNeighborRequest> {
    static Result<Json> encode(const PaneNeighborRequest& value);
    static Result<PaneNeighborRequest> decode(const Json& value);
};

template <>
struct Codec<ParkTabsRequest> {
    static Result<Json> encode(const ParkTabsRequest& value);
    static Result<ParkTabsRequest> decode(const Json& value);
};

template <>
struct Codec<PasteImageRequest> {
    static Result<Json> encode(const PasteImageRequest& value);
    static Result<PasteImageRequest> decode(const Json& value);
};

template <>
struct Codec<PasteImageResult> {
    static Result<Json> encode(const PasteImageResult& value);
    static Result<PasteImageResult> decode(const Json& value);
};

template <>
struct Codec<PinWorkspaceRequest> {
    static Result<Json> encode(const PinWorkspaceRequest& value);
    static Result<PinWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<PingRequest> {
    static Result<Json> encode(const PingRequest& value);
    static Result<PingRequest> decode(const Json& value);
};

template <>
struct Codec<ProcessCensusRequest> {
    static Result<Json> encode(const ProcessCensusRequest& value);
    static Result<ProcessCensusRequest> decode(const Json& value);
};

template <>
struct Codec<ProcessInfoRequest> {
    static Result<Json> encode(const ProcessInfoRequest& value);
    static Result<ProcessInfoRequest> decode(const Json& value);
};

template <>
struct Codec<ProgramResumeRecordsRequest> {
    static Result<Json> encode(const ProgramResumeRecordsRequest& value);
    static Result<ProgramResumeRecordsRequest> decode(const Json& value);
};

template <>
struct Codec<PutBlobRequest> {
    static Result<Json> encode(const PutBlobRequest& value);
    static Result<PutBlobRequest> decode(const Json& value);
};

template <>
struct Codec<PutFrontendProjectionRequest> {
    static Result<Json> encode(const PutFrontendProjectionRequest& value);
    static Result<PutFrontendProjectionRequest> decode(const Json& value);
};

template <>
struct Codec<PutSessionRequest> {
    static Result<Json> encode(const PutSessionRequest& value);
    static Result<PutSessionRequest> decode(const Json& value);
};

template <>
struct Codec<QuickTerminalRequest> {
    static Result<Json> encode(const QuickTerminalRequest& value);
    static Result<QuickTerminalRequest> decode(const Json& value);
};

template <>
struct Codec<ReadScreenRequest> {
    static Result<Json> encode(const ReadScreenRequest& value);
    static Result<ReadScreenRequest> decode(const Json& value);
};

template <>
struct Codec<ReadScrollbackRequest> {
    static Result<Json> encode(const ReadScrollbackRequest& value);
    static Result<ReadScrollbackRequest> decode(const Json& value);
};

template <>
struct Codec<ReattachViewRequest> {
    static Result<Json> encode(const ReattachViewRequest& value);
    static Result<ReattachViewRequest> decode(const Json& value);
};

template <>
struct Codec<RecordNotificationDeliveryRequest> {
    static Result<Json> encode(const RecordNotificationDeliveryRequest& value);
    static Result<RecordNotificationDeliveryRequest> decode(const Json& value);
};

template <>
struct Codec<RegisterBrowserProviderRequest> {
    static Result<Json> encode(const RegisterBrowserProviderRequest& value);
    static Result<RegisterBrowserProviderRequest> decode(const Json& value);
};

template <>
struct Codec<ReleaseAttachedViewSizeRequest> {
    static Result<Json> encode(const ReleaseAttachedViewSizeRequest& value);
    static Result<ReleaseAttachedViewSizeRequest> decode(const Json& value);
};

template <>
struct Codec<ReleaseSurfaceSizeRequest> {
    static Result<Json> encode(const ReleaseSurfaceSizeRequest& value);
    static Result<ReleaseSurfaceSizeRequest> decode(const Json& value);
};

template <>
struct Codec<ReleaseWorkspaceNamesRequest> {
    static Result<Json> encode(const ReleaseWorkspaceNamesRequest& value);
    static Result<ReleaseWorkspaceNamesRequest> decode(const Json& value);
};

template <>
struct Codec<ReloadConfigRequest> {
    static Result<Json> encode(const ReloadConfigRequest& value);
    static Result<ReloadConfigRequest> decode(const Json& value);
};

template <>
struct Codec<ReloadConfigResult> {
    static Result<Json> encode(const ReloadConfigResult& value);
    static Result<ReloadConfigResult> decode(const Json& value);
};

template <>
struct Codec<RemoteHostAppRequest> {
    static Result<Json> encode(const RemoteHostAppRequest& value);
    static Result<RemoteHostAppRequest> decode(const Json& value);
};

template <>
struct Codec<RemoteHostCallRequest> {
    static Result<Json> encode(const RemoteHostCallRequest& value);
    static Result<RemoteHostCallRequest> decode(const Json& value);
};

template <>
struct Codec<RemoteHostConfigRequest> {
    static Result<Json> encode(const RemoteHostConfigRequest& value);
    static Result<RemoteHostConfigRequest> decode(const Json& value);
};

template <>
struct Codec<RemoteHostStatusRequest> {
    static Result<Json> encode(const RemoteHostStatusRequest& value);
    static Result<RemoteHostStatusRequest> decode(const Json& value);
};

template <>
struct Codec<RemoteTerminalSnapshotRequest> {
    static Result<Json> encode(const RemoteTerminalSnapshotRequest& value);
    static Result<RemoteTerminalSnapshotRequest> decode(const Json& value);
};

template <>
struct Codec<RemoveScreensFromScreenGroupRequest> {
    static Result<Json> encode(const RemoveScreensFromScreenGroupRequest& value);
    static Result<RemoveScreensFromScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<RemoveTabsFromTabGroupRequest> {
    static Result<Json> encode(const RemoveTabsFromTabGroupRequest& value);
    static Result<RemoveTabsFromTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<RemoveTabsFromTabGroupResult> {
    static Result<Json> encode(const RemoveTabsFromTabGroupResult& value);
    static Result<RemoveTabsFromTabGroupResult> decode(const Json& value);
};

template <>
struct Codec<RenamePaneRequest> {
    static Result<Json> encode(const RenamePaneRequest& value);
    static Result<RenamePaneRequest> decode(const Json& value);
};

template <>
struct Codec<RenameProviderManagedWorkspaceRequest> {
    static Result<Json> encode(const RenameProviderManagedWorkspaceRequest& value);
    static Result<RenameProviderManagedWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<RenameScreenRequest> {
    static Result<Json> encode(const RenameScreenRequest& value);
    static Result<RenameScreenRequest> decode(const Json& value);
};

template <>
struct Codec<RenameSurfaceRequest> {
    static Result<Json> encode(const RenameSurfaceRequest& value);
    static Result<RenameSurfaceRequest> decode(const Json& value);
};

template <>
struct Codec<RenameWorkspaceRequest> {
    static Result<Json> encode(const RenameWorkspaceRequest& value);
    static Result<RenameWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<ReopenSavedScreenGroupRequest> {
    static Result<Json> encode(const ReopenSavedScreenGroupRequest& value);
    static Result<ReopenSavedScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<ReopenSavedTabGroupRequest> {
    static Result<Json> encode(const ReopenSavedTabGroupRequest& value);
    static Result<ReopenSavedTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<ReportAgentRequest> {
    static Result<Json> encode(const ReportAgentRequest& value);
    static Result<ReportAgentRequest> decode(const Json& value);
};

template <>
struct Codec<ReportFocusRequest> {
    static Result<Json> encode(const ReportFocusRequest& value);
    static Result<ReportFocusRequest> decode(const Json& value);
};

template <>
struct Codec<ResizeAttachedViewRequest> {
    static Result<Json> encode(const ResizeAttachedViewRequest& value);
    static Result<ResizeAttachedViewRequest> decode(const Json& value);
};

template <>
struct Codec<ResizeSurfaceRequest> {
    static Result<Json> encode(const ResizeSurfaceRequest& value);
    static Result<ResizeSurfaceRequest> decode(const Json& value);
};

template <>
struct Codec<ResolveTerminalRequest> {
    static Result<Json> encode(const ResolveTerminalRequest& value);
    static Result<ResolveTerminalRequest> decode(const Json& value);
};

template <>
struct Codec<RestartTabRequest> {
    static Result<Json> encode(const RestartTabRequest& value);
    static Result<RestartTabRequest> decode(const Json& value);
};

template <>
struct Codec<RunRequest> {
    static Result<Json> encode(const RunRequest& value);
    static Result<RunRequest> decode(const Json& value);
};

template <>
struct Codec<SaveScreenGroupRequest> {
    static Result<Json> encode(const SaveScreenGroupRequest& value);
    static Result<SaveScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<SaveTabGroupRequest> {
    static Result<Json> encode(const SaveTabGroupRequest& value);
    static Result<SaveTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<SaveTabGroupResult> {
    static Result<Json> encode(const SaveTabGroupResult& value);
    static Result<SaveTabGroupResult> decode(const Json& value);
};

template <>
struct Codec<ScrollSurfaceRequest> {
    static Result<Json> encode(const ScrollSurfaceRequest& value);
    static Result<ScrollSurfaceRequest> decode(const Json& value);
};

template <>
struct Codec<SelectScreenRequest> {
    static Result<Json> encode(const SelectScreenRequest& value);
    static Result<SelectScreenRequest> decode(const Json& value);
};

template <>
struct Codec<SelectTabRequest> {
    static Result<Json> encode(const SelectTabRequest& value);
    static Result<SelectTabRequest> decode(const Json& value);
};

template <>
struct Codec<SelectWorkspaceRequest> {
    static Result<Json> encode(const SelectWorkspaceRequest& value);
    static Result<SelectWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<SendRequest> {
    static Result<Json> encode(const SendRequest& value);
    static Result<SendRequest> decode(const Json& value);
};

template <>
struct Codec<SendResult> {
    static Result<Json> encode(const SendResult& value);
    static Result<SendResult> decode(const Json& value);
};

template <>
struct Codec<SendKeyRequest> {
    static Result<Json> encode(const SendKeyRequest& value);
    static Result<SendKeyRequest> decode(const Json& value);
};

template <>
struct Codec<ServerStatsRequest> {
    static Result<Json> encode(const ServerStatsRequest& value);
    static Result<ServerStatsRequest> decode(const Json& value);
};

template <>
struct Codec<SetAttachVisibilityRequest> {
    static Result<Json> encode(const SetAttachVisibilityRequest& value);
    static Result<SetAttachVisibilityRequest> decode(const Json& value);
};

template <>
struct Codec<SetAttachVisibilityResult> {
    static Result<Json> encode(const SetAttachVisibilityResult& value);
    static Result<SetAttachVisibilityResult> decode(const Json& value);
};

template <>
struct Codec<SetCellPixelsRequest> {
    static Result<Json> encode(const SetCellPixelsRequest& value);
    static Result<SetCellPixelsRequest> decode(const Json& value);
};

template <>
struct Codec<SetClientInfoRequest> {
    static Result<Json> encode(const SetClientInfoRequest& value);
    static Result<SetClientInfoRequest> decode(const Json& value);
};

template <>
struct Codec<SetClientSizingRequest> {
    static Result<Json> encode(const SetClientSizingRequest& value);
    static Result<SetClientSizingRequest> decode(const Json& value);
};

template <>
struct Codec<SetColumnDockRequest> {
    static Result<Json> encode(const SetColumnDockRequest& value);
    static Result<SetColumnDockRequest> decode(const Json& value);
};

template <>
struct Codec<SetDefaultColorsRequest> {
    static Result<Json> encode(const SetDefaultColorsRequest& value);
    static Result<SetDefaultColorsRequest> decode(const Json& value);
};

template <>
struct Codec<SetDividerVisibleRequest> {
    static Result<Json> encode(const SetDividerVisibleRequest& value);
    static Result<SetDividerVisibleRequest> decode(const Json& value);
};

template <>
struct Codec<SetFrontendBrowserHistoryRequest> {
    static Result<Json> encode(const SetFrontendBrowserHistoryRequest& value);
    static Result<SetFrontendBrowserHistoryRequest> decode(const Json& value);
};

template <>
struct Codec<SetHostSizePolicyRequest> {
    static Result<Json> encode(const SetHostSizePolicyRequest& value);
    static Result<SetHostSizePolicyRequest> decode(const Json& value);
};

template <>
struct Codec<SetLayoutSizesRequest> {
    static Result<Json> encode(const SetLayoutSizesRequest& value);
    static Result<SetLayoutSizesRequest> decode(const Json& value);
};

template <>
struct Codec<SetPersonalTerminalRequest> {
    static Result<Json> encode(const SetPersonalTerminalRequest& value);
    static Result<SetPersonalTerminalRequest> decode(const Json& value);
};

template <>
struct Codec<SetPersonalWorkspaceRequest> {
    static Result<Json> encode(const SetPersonalWorkspaceRequest& value);
    static Result<SetPersonalWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<SetProfileFollowsRequest> {
    static Result<Json> encode(const SetProfileFollowsRequest& value);
    static Result<SetProfileFollowsRequest> decode(const Json& value);
};

template <>
struct Codec<SetRatioRequest> {
    static Result<Json> encode(const SetRatioRequest& value);
    static Result<SetRatioRequest> decode(const Json& value);
};

template <>
struct Codec<SetRowHeightsRequest> {
    static Result<Json> encode(const SetRowHeightsRequest& value);
    static Result<SetRowHeightsRequest> decode(const Json& value);
};

template <>
struct Codec<SetScreenMetadataRequest> {
    static Result<Json> encode(const SetScreenMetadataRequest& value);
    static Result<SetScreenMetadataRequest> decode(const Json& value);
};

template <>
struct Codec<SetScreenPinnedRequest> {
    static Result<Json> encode(const SetScreenPinnedRequest& value);
    static Result<SetScreenPinnedRequest> decode(const Json& value);
};

template <>
struct Codec<SetSessionIconRequest> {
    static Result<Json> encode(const SetSessionIconRequest& value);
    static Result<SetSessionIconRequest> decode(const Json& value);
};

template <>
struct Codec<SetSizeCountsRequest> {
    static Result<Json> encode(const SetSizeCountsRequest& value);
    static Result<SetSizeCountsRequest> decode(const Json& value);
};

template <>
struct Codec<SetSizePolicyRequest> {
    static Result<Json> encode(const SetSizePolicyRequest& value);
    static Result<SetSizePolicyRequest> decode(const Json& value);
};

template <>
struct Codec<SetSplitRatioRequest> {
    static Result<Json> encode(const SetSplitRatioRequest& value);
    static Result<SetSplitRatioRequest> decode(const Json& value);
};

template <>
struct Codec<SetTabPinnedRequest> {
    static Result<Json> encode(const SetTabPinnedRequest& value);
    static Result<SetTabPinnedRequest> decode(const Json& value);
};

template <>
struct Codec<SetTerminalCommandHistoryRequest> {
    static Result<Json> encode(const SetTerminalCommandHistoryRequest& value);
    static Result<SetTerminalCommandHistoryRequest> decode(const Json& value);
};

template <>
struct Codec<SetTerminalIdlePolicyRequest> {
    static Result<Json> encode(const SetTerminalIdlePolicyRequest& value);
    static Result<SetTerminalIdlePolicyRequest> decode(const Json& value);
};

template <>
struct Codec<SetTerminalKeepRequest> {
    static Result<Json> encode(const SetTerminalKeepRequest& value);
    static Result<SetTerminalKeepRequest> decode(const Json& value);
};

template <>
struct Codec<SetTerminalTailPinRequest> {
    static Result<Json> encode(const SetTerminalTailPinRequest& value);
    static Result<SetTerminalTailPinRequest> decode(const Json& value);
};

template <>
struct Codec<SetViewportPaneWidthRequest> {
    static Result<Json> encode(const SetViewportPaneWidthRequest& value);
    static Result<SetViewportPaneWidthRequest> decode(const Json& value);
};

template <>
struct Codec<SetWindowTitleRequest> {
    static Result<Json> encode(const SetWindowTitleRequest& value);
    static Result<SetWindowTitleRequest> decode(const Json& value);
};

template <>
struct Codec<SetWorkspaceLabelRequest> {
    static Result<Json> encode(const SetWorkspaceLabelRequest& value);
    static Result<SetWorkspaceLabelRequest> decode(const Json& value);
};

template <>
struct Codec<SetWorkspaceMetadataRequest> {
    static Result<Json> encode(const SetWorkspaceMetadataRequest& value);
    static Result<SetWorkspaceMetadataRequest> decode(const Json& value);
};

template <>
struct Codec<ShellReadRequest> {
    static Result<Json> encode(const ShellReadRequest& value);
    static Result<ShellReadRequest> decode(const Json& value);
};

template <>
struct Codec<ShellRunRequest> {
    static Result<Json> encode(const ShellRunRequest& value);
    static Result<ShellRunRequest> decode(const Json& value);
};

template <>
struct Codec<ShellStopRequest> {
    static Result<Json> encode(const ShellStopRequest& value);
    static Result<ShellStopRequest> decode(const Json& value);
};

template <>
struct Codec<ShutdownDaemonRequest> {
    static Result<Json> encode(const ShutdownDaemonRequest& value);
    static Result<ShutdownDaemonRequest> decode(const Json& value);
};

template <>
struct Codec<SidebarPluginRequest> {
    static Result<Json> encode(const SidebarPluginRequest& value);
    static Result<SidebarPluginRequest> decode(const Json& value);
};

template <>
struct Codec<SnapshotRequestRequest> {
    static Result<Json> encode(const SnapshotRequestRequest& value);
    static Result<SnapshotRequestRequest> decode(const Json& value);
};

template <>
struct Codec<SplitRequest> {
    static Result<Json> encode(const SplitRequest& value);
    static Result<SplitRequest> decode(const Json& value);
};

template <>
struct Codec<SubscribeRequest> {
    static Result<Json> encode(const SubscribeRequest& value);
    static Result<SubscribeRequest> decode(const Json& value);
};

template <>
struct Codec<SubscribeActivityRequest> {
    static Result<Json> encode(const SubscribeActivityRequest& value);
    static Result<SubscribeActivityRequest> decode(const Json& value);
};

template <>
struct Codec<SwapPaneRequest> {
    static Result<Json> encode(const SwapPaneRequest& value);
    static Result<SwapPaneRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalClipboardReplyRequest> {
    static Result<Json> encode(const TerminalClipboardReplyRequest& value);
    static Result<TerminalClipboardReplyRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalClipboardSubscribeRequest> {
    static Result<Json> encode(const TerminalClipboardSubscribeRequest& value);
    static Result<TerminalClipboardSubscribeRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalCommandContextRequest> {
    static Result<Json> encode(const TerminalCommandContextRequest& value);
    static Result<TerminalCommandContextRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalEventsRequest> {
    static Result<Json> encode(const TerminalEventsRequest& value);
    static Result<TerminalEventsRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalFindRequest> {
    static Result<Json> encode(const TerminalFindRequest& value);
    static Result<TerminalFindRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalHistoryRequest> {
    static Result<Json> encode(const TerminalHistoryRequest& value);
    static Result<TerminalHistoryRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalLastCommandRequest> {
    static Result<Json> encode(const TerminalLastCommandRequest& value);
    static Result<TerminalLastCommandRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalPortsRequest> {
    static Result<Json> encode(const TerminalPortsRequest& value);
    static Result<TerminalPortsRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalReadRangeRequest> {
    static Result<Json> encode(const TerminalReadRangeRequest& value);
    static Result<TerminalReadRangeRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalResourcesRequest> {
    static Result<Json> encode(const TerminalResourcesRequest& value);
    static Result<TerminalResourcesRequest> decode(const Json& value);
};

template <>
struct Codec<TerminalResumeCommandRequest> {
    static Result<Json> encode(const TerminalResumeCommandRequest& value);
    static Result<TerminalResumeCommandRequest> decode(const Json& value);
};

template <>
struct Codec<UndoLayoutRequest> {
    static Result<Json> encode(const UndoLayoutRequest& value);
    static Result<UndoLayoutRequest> decode(const Json& value);
};

template <>
struct Codec<UngroupScreenGroupRequest> {
    static Result<Json> encode(const UngroupScreenGroupRequest& value);
    static Result<UngroupScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<UngroupTabGroupRequest> {
    static Result<Json> encode(const UngroupTabGroupRequest& value);
    static Result<UngroupTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<UngroupTabGroupResult> {
    static Result<Json> encode(const UngroupTabGroupResult& value);
    static Result<UngroupTabGroupResult> decode(const Json& value);
};

template <>
struct Codec<UnpinWorkspaceRequest> {
    static Result<Json> encode(const UnpinWorkspaceRequest& value);
    static Result<UnpinWorkspaceRequest> decode(const Json& value);
};

template <>
struct Codec<UnregisterBrowserProviderRequest> {
    static Result<Json> encode(const UnregisterBrowserProviderRequest& value);
    static Result<UnregisterBrowserProviderRequest> decode(const Json& value);
};

template <>
struct Codec<UnsaveScreenGroupRequest> {
    static Result<Json> encode(const UnsaveScreenGroupRequest& value);
    static Result<UnsaveScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<UnsaveTabGroupRequest> {
    static Result<Json> encode(const UnsaveTabGroupRequest& value);
    static Result<UnsaveTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<UnsaveTabGroupResult> {
    static Result<Json> encode(const UnsaveTabGroupResult& value);
    static Result<UnsaveTabGroupResult> decode(const Json& value);
};

template <>
struct Codec<UpdateBookmarkRequest> {
    static Result<Json> encode(const UpdateBookmarkRequest& value);
    static Result<UpdateBookmarkRequest> decode(const Json& value);
};

template <>
struct Codec<UpdateBrowserProfileRequest> {
    static Result<Json> encode(const UpdateBrowserProfileRequest& value);
    static Result<UpdateBrowserProfileRequest> decode(const Json& value);
};

template <>
struct Codec<UpdateFrontendBrowserTabRequest> {
    static Result<Json> encode(const UpdateFrontendBrowserTabRequest& value);
    static Result<UpdateFrontendBrowserTabRequest> decode(const Json& value);
};

template <>
struct Codec<UpdatePersonalGroupRequest> {
    static Result<Json> encode(const UpdatePersonalGroupRequest& value);
    static Result<UpdatePersonalGroupRequest> decode(const Json& value);
};

template <>
struct Codec<UpdateProfileRequest> {
    static Result<Json> encode(const UpdateProfileRequest& value);
    static Result<UpdateProfileRequest> decode(const Json& value);
};

template <>
struct Codec<UpdateRemoteTerminalTabRequest> {
    static Result<Json> encode(const UpdateRemoteTerminalTabRequest& value);
    static Result<UpdateRemoteTerminalTabRequest> decode(const Json& value);
};

template <>
struct Codec<UpdateScreenGroupRequest> {
    static Result<Json> encode(const UpdateScreenGroupRequest& value);
    static Result<UpdateScreenGroupRequest> decode(const Json& value);
};

template <>
struct Codec<UpdateTabGroupRequest> {
    static Result<Json> encode(const UpdateTabGroupRequest& value);
    static Result<UpdateTabGroupRequest> decode(const Json& value);
};

template <>
struct Codec<UpdateWorkspaceGroupRequest> {
    static Result<Json> encode(const UpdateWorkspaceGroupRequest& value);
    static Result<UpdateWorkspaceGroupRequest> decode(const Json& value);
};

template <>
struct Codec<UrlOpenRequest> {
    static Result<Json> encode(const UrlOpenRequest& value);
    static Result<UrlOpenRequest> decode(const Json& value);
};

template <>
struct Codec<UrlOpenClaimRequest> {
    static Result<Json> encode(const UrlOpenClaimRequest& value);
    static Result<UrlOpenClaimRequest> decode(const Json& value);
};

template <>
struct Codec<UrlOpenResultRequest> {
    static Result<Json> encode(const UrlOpenResultRequest& value);
    static Result<UrlOpenResultRequest> decode(const Json& value);
};

template <>
struct Codec<UrlOpenSubscribeRequest> {
    static Result<Json> encode(const UrlOpenSubscribeRequest& value);
    static Result<UrlOpenSubscribeRequest> decode(const Json& value);
};

template <>
struct Codec<VaultEnvRequest> {
    static Result<Json> encode(const VaultEnvRequest& value);
    static Result<VaultEnvRequest> decode(const Json& value);
};

template <>
struct Codec<VtStateRequest> {
    static Result<Json> encode(const VtStateRequest& value);
    static Result<VtStateRequest> decode(const Json& value);
};

template <>
struct Codec<WaitForRequest> {
    static Result<Json> encode(const WaitForRequest& value);
    static Result<WaitForRequest> decode(const Json& value);
};

template <>
struct Codec<WsListenRequest> {
    static Result<Json> encode(const WsListenRequest& value);
    static Result<WsListenRequest> decode(const Json& value);
};

template <>
struct Codec<ZoomPaneRequest> {
    static Result<Json> encode(const ZoomPaneRequest& value);
    static Result<ZoomPaneRequest> decode(const Json& value);
};

template <>
struct Codec<ActivityChangedEvent> {
    static Result<Json> encode(const ActivityChangedEvent& value);
    static Result<ActivityChangedEvent> decode(const Json& value);
};

template <>
struct Codec<AgentChangedEvent> {
    static Result<Json> encode(const AgentChangedEvent& value);
    static Result<AgentChangedEvent> decode(const Json& value);
};

template <>
struct Codec<AgentCliFrameEvent> {
    static Result<Json> encode(const AgentCliFrameEvent& value);
    static Result<AgentCliFrameEvent> decode(const Json& value);
};

template <>
struct Codec<AgentCliLeanEvent> {
    static Result<Json> encode(const AgentCliLeanEvent& value);
    static Result<AgentCliLeanEvent> decode(const Json& value);
};

template <>
struct Codec<AgentInventoryChangedEvent> {
    static Result<Json> encode(const AgentInventoryChangedEvent& value);
    static Result<AgentInventoryChangedEvent> decode(const Json& value);
};

template <>
struct Codec<AgentInventoryWatchEndedEvent> {
    static Result<Json> encode(const AgentInventoryWatchEndedEvent& value);
    static Result<AgentInventoryWatchEndedEvent> decode(const Json& value);
};

template <>
struct Codec<AgentPresenceChangedEvent> {
    static Result<Json> encode(const AgentPresenceChangedEvent& value);
    static Result<AgentPresenceChangedEvent> decode(const Json& value);
};

template <>
struct Codec<AgentSessionShareChangedEvent> {
    static Result<Json> encode(const AgentSessionShareChangedEvent& value);
    static Result<AgentSessionShareChangedEvent> decode(const Json& value);
};

template <>
struct Codec<AppsCloudMachineEvent> {
    static Result<Json> encode(const AppsCloudMachineEvent& value);
    static Result<AppsCloudMachineEvent> decode(const Json& value);
};

template <>
struct Codec<BellEvent> {
    static Result<Json> encode(const BellEvent& value);
    static Result<BellEvent> decode(const Json& value);
};

template <>
struct Codec<BookmarksChangedEvent> {
    static Result<Json> encode(const BookmarksChangedEvent& value);
    static Result<BookmarksChangedEvent> decode(const Json& value);
};

template <>
struct Codec<BrowserStateEvent> {
    static Result<Json> encode(const BrowserStateEvent& value);
    static Result<BrowserStateEvent> decode(const Json& value);
};

template <>
struct Codec<ChiefChangedEvent> {
    static Result<Json> encode(const ChiefChangedEvent& value);
    static Result<ChiefChangedEvent> decode(const Json& value);
};

template <>
struct Codec<ClientAttachedEvent> {
    static Result<Json> encode(const ClientAttachedEvent& value);
    static Result<ClientAttachedEvent> decode(const Json& value);
};

template <>
struct Codec<ClientChangedEvent> {
    static Result<Json> encode(const ClientChangedEvent& value);
    static Result<ClientChangedEvent> decode(const Json& value);
};

template <>
struct Codec<ClientDetachedEvent> {
    static Result<Json> encode(const ClientDetachedEvent& value);
    static Result<ClientDetachedEvent> decode(const Json& value);
};

template <>
struct Codec<ClientDisconnectedByEvent> {
    static Result<Json> encode(const ClientDisconnectedByEvent& value);
    static Result<ClientDisconnectedByEvent> decode(const Json& value);
};

template <>
struct Codec<ClientListInvalidatedEvent> {
    static Result<Json> encode(const ClientListInvalidatedEvent& value);
    static Result<ClientListInvalidatedEvent> decode(const Json& value);
};

template <>
struct Codec<CloudConversationChangedEvent> {
    static Result<Json> encode(const CloudConversationChangedEvent& value);
    static Result<CloudConversationChangedEvent> decode(const Json& value);
};

template <>
struct Codec<CloudConversationLiveEvent> {
    static Result<Json> encode(const CloudConversationLiveEvent& value);
    static Result<CloudConversationLiveEvent> decode(const Json& value);
};

template <>
struct Codec<CloudConversationPresenceEvent> {
    static Result<Json> encode(const CloudConversationPresenceEvent& value);
    static Result<CloudConversationPresenceEvent> decode(const Json& value);
};

template <>
struct Codec<CloudConversationResyncedEvent> {
    static Result<Json> encode(const CloudConversationResyncedEvent& value);
    static Result<CloudConversationResyncedEvent> decode(const Json& value);
};

template <>
struct Codec<CloudConversationRunChangedEvent> {
    static Result<Json> encode(const CloudConversationRunChangedEvent& value);
    static Result<CloudConversationRunChangedEvent> decode(const Json& value);
};

template <>
struct Codec<CloudConversationTypingEvent> {
    static Result<Json> encode(const CloudConversationTypingEvent& value);
    static Result<CloudConversationTypingEvent> decode(const Json& value);
};

template <>
struct Codec<CloudHostReplicaNeededEvent> {
    static Result<Json> encode(const CloudHostReplicaNeededEvent& value);
    static Result<CloudHostReplicaNeededEvent> decode(const Json& value);
};

template <>
struct Codec<CloudInboxChangedEvent> {
    static Result<Json> encode(const CloudInboxChangedEvent& value);
    static Result<CloudInboxChangedEvent> decode(const Json& value);
};

template <>
struct Codec<CloudInboxResetEvent> {
    static Result<Json> encode(const CloudInboxResetEvent& value);
    static Result<CloudInboxResetEvent> decode(const Json& value);
};

template <>
struct Codec<CloudMuxResyncedEvent> {
    static Result<Json> encode(const CloudMuxResyncedEvent& value);
    static Result<CloudMuxResyncedEvent> decode(const Json& value);
};

template <>
struct Codec<CloudMuxWakeEvent> {
    static Result<Json> encode(const CloudMuxWakeEvent& value);
    static Result<CloudMuxWakeEvent> decode(const Json& value);
};

template <>
struct Codec<CloudSessionNeededEvent> {
    static Result<Json> encode(const CloudSessionNeededEvent& value);
    static Result<CloudSessionNeededEvent> decode(const Json& value);
};

template <>
struct Codec<CloudSubscriptionStateEvent> {
    static Result<Json> encode(const CloudSubscriptionStateEvent& value);
    static Result<CloudSubscriptionStateEvent> decode(const Json& value);
};

template <>
struct Codec<ColorsChangedEvent> {
    static Result<Json> encode(const ColorsChangedEvent& value);
    static Result<ColorsChangedEvent> decode(const Json& value);
};

template <>
struct Codec<ConfigReloadRequestedEvent> {
    static Result<Json> encode(const ConfigReloadRequestedEvent& value);
    static Result<ConfigReloadRequestedEvent> decode(const Json& value);
};

template <>
struct Codec<ConversationChangedEvent> {
    static Result<Json> encode(const ConversationChangedEvent& value);
    static Result<ConversationChangedEvent> decode(const Json& value);
};

template <>
struct Codec<ConversationDraftEvent> {
    static Result<Json> encode(const ConversationDraftEvent& value);
    static Result<ConversationDraftEvent> decode(const Json& value);
};

template <>
struct Codec<ConversationInboxChangedEvent> {
    static Result<Json> encode(const ConversationInboxChangedEvent& value);
    static Result<ConversationInboxChangedEvent> decode(const Json& value);
};

template <>
struct Codec<ConversationLiveEvent> {
    static Result<Json> encode(const ConversationLiveEvent& value);
    static Result<ConversationLiveEvent> decode(const Json& value);
};

template <>
struct Codec<ConversationRunChangedEvent> {
    static Result<Json> encode(const ConversationRunChangedEvent& value);
    static Result<ConversationRunChangedEvent> decode(const Json& value);
};

template <>
struct Codec<ConversationScheduledChangedEvent> {
    static Result<Json> encode(const ConversationScheduledChangedEvent& value);
    static Result<ConversationScheduledChangedEvent> decode(const Json& value);
};

template <>
struct Codec<ConversationTypingEvent> {
    static Result<Json> encode(const ConversationTypingEvent& value);
    static Result<ConversationTypingEvent> decode(const Json& value);
};

template <>
struct Codec<DaemonShutdownEvent> {
    static Result<Json> encode(const DaemonShutdownEvent& value);
    static Result<DaemonShutdownEvent> decode(const Json& value);
};

template <>
struct Codec<DetachedEvent> {
    static Result<Json> encode(const DetachedEvent& value);
    static Result<DetachedEvent> decode(const Json& value);
};

template <>
struct Codec<DeviceSetupStepEvent> {
    static Result<Json> encode(const DeviceSetupStepEvent& value);
    static Result<DeviceSetupStepEvent> decode(const Json& value);
};

template <>
struct Codec<EmptyEvent> {
    static Result<Json> encode(const EmptyEvent& value);
    static Result<EmptyEvent> decode(const Json& value);
};

template <>
struct Codec<FeedReportsChangedEvent> {
    static Result<Json> encode(const FeedReportsChangedEvent& value);
    static Result<FeedReportsChangedEvent> decode(const Json& value);
};

template <>
struct Codec<FeedViewChangedEvent> {
    static Result<Json> encode(const FeedViewChangedEvent& value);
    static Result<FeedViewChangedEvent> decode(const Json& value);
};

template <>
struct Codec<FrameEvent> {
    static Result<Json> encode(const FrameEvent& value);
    static Result<FrameEvent> decode(const Json& value);
};

template <>
struct Codec<FrontendProjectionChangedEvent> {
    static Result<Json> encode(const FrontendProjectionChangedEvent& value);
    static Result<FrontendProjectionChangedEvent> decode(const Json& value);
};

template <>
struct Codec<GraphicsStatusEvent> {
    static Result<Json> encode(const GraphicsStatusEvent& value);
    static Result<GraphicsStatusEvent> decode(const Json& value);
};

template <>
struct Codec<HistoryChangedEvent> {
    static Result<Json> encode(const HistoryChangedEvent& value);
    static Result<HistoryChangedEvent> decode(const Json& value);
};

template <>
struct Codec<KeybindingsChangedEvent> {
    static Result<Json> encode(const KeybindingsChangedEvent& value);
    static Result<KeybindingsChangedEvent> decode(const Json& value);
};

template <>
struct Codec<LayoutChangedEvent> {
    static Result<Json> encode(const LayoutChangedEvent& value);
    static Result<LayoutChangedEvent> decode(const Json& value);
};

template <>
struct Codec<MachineUsageChangedEvent> {
    static Result<Json> encode(const MachineUsageChangedEvent& value);
    static Result<MachineUsageChangedEvent> decode(const Json& value);
};

template <>
struct Codec<NotificationEvent> {
    static Result<Json> encode(const NotificationEvent& value);
    static Result<NotificationEvent> decode(const Json& value);
};

template <>
struct Codec<OutputEvent> {
    static Result<Json> encode(const OutputEvent& value);
    static Result<OutputEvent> decode(const Json& value);
};

template <>
struct Codec<OverflowEvent> {
    static Result<Json> encode(const OverflowEvent& value);
    static Result<OverflowEvent> decode(const Json& value);
};

template <>
struct Codec<PairingRequestedEvent> {
    static Result<Json> encode(const PairingRequestedEvent& value);
    static Result<PairingRequestedEvent> decode(const Json& value);
};

template <>
struct Codec<PairingResolvedEvent> {
    static Result<Json> encode(const PairingResolvedEvent& value);
    static Result<PairingResolvedEvent> decode(const Json& value);
};

template <>
struct Codec<PaneAddedEvent> {
    static Result<Json> encode(const PaneAddedEvent& value);
    static Result<PaneAddedEvent> decode(const Json& value);
};

template <>
struct Codec<PaneClosedEvent> {
    static Result<Json> encode(const PaneClosedEvent& value);
    static Result<PaneClosedEvent> decode(const Json& value);
};

template <>
struct Codec<ParticipantAvatarChangedEvent> {
    static Result<Json> encode(const ParticipantAvatarChangedEvent& value);
    static Result<ParticipantAvatarChangedEvent> decode(const Json& value);
};

template <>
struct Codec<PersonalChangedEvent> {
    static Result<Json> encode(const PersonalChangedEvent& value);
    static Result<PersonalChangedEvent> decode(const Json& value);
};

template <>
struct Codec<PhoneOpenLinkEvent> {
    static Result<Json> encode(const PhoneOpenLinkEvent& value);
    static Result<PhoneOpenLinkEvent> decode(const Json& value);
};

template <>
struct Codec<ProgramStatusChangedEvent> {
    static Result<Json> encode(const ProgramStatusChangedEvent& value);
    static Result<ProgramStatusChangedEvent> decode(const Json& value);
};

template <>
struct Codec<RenderDeltaEvent> {
    static Result<Json> encode(const RenderDeltaEvent& value);
    static Result<RenderDeltaEvent> decode(const Json& value);
};

template <>
struct Codec<RenderStateEvent> {
    static Result<Json> encode(const RenderStateEvent& value);
    static Result<RenderStateEvent> decode(const Json& value);
};

template <>
struct Codec<ResizedEvent> {
    static Result<Json> encode(const ResizedEvent& value);
    static Result<ResizedEvent> decode(const Json& value);
};

template <>
struct Codec<ScreenAddedEvent> {
    static Result<Json> encode(const ScreenAddedEvent& value);
    static Result<ScreenAddedEvent> decode(const Json& value);
};

template <>
struct Codec<ScreenChangedEvent> {
    static Result<Json> encode(const ScreenChangedEvent& value);
    static Result<ScreenChangedEvent> decode(const Json& value);
};

template <>
struct Codec<ScreenClosedEvent> {
    static Result<Json> encode(const ScreenClosedEvent& value);
    static Result<ScreenClosedEvent> decode(const Json& value);
};

template <>
struct Codec<ScreenDeviceChangedEvent> {
    static Result<Json> encode(const ScreenDeviceChangedEvent& value);
    static Result<ScreenDeviceChangedEvent> decode(const Json& value);
};

template <>
struct Codec<ScreenRenamedEvent> {
    static Result<Json> encode(const ScreenRenamedEvent& value);
    static Result<ScreenRenamedEvent> decode(const Json& value);
};

template <>
struct Codec<ScrollChangedEvent> {
    static Result<Json> encode(const ScrollChangedEvent& value);
    static Result<ScrollChangedEvent> decode(const Json& value);
};

template <>
struct Codec<SelectionChangedEvent> {
    static Result<Json> encode(const SelectionChangedEvent& value);
    static Result<SelectionChangedEvent> decode(const Json& value);
};

template <>
struct Codec<SettingsChangedEvent> {
    static Result<Json> encode(const SettingsChangedEvent& value);
    static Result<SettingsChangedEvent> decode(const Json& value);
};

template <>
struct Codec<SidebarDocChangedEvent> {
    static Result<Json> encode(const SidebarDocChangedEvent& value);
    static Result<SidebarDocChangedEvent> decode(const Json& value);
};

template <>
struct Codec<SizeStateEvent> {
    static Result<Json> encode(const SizeStateEvent& value);
    static Result<SizeStateEvent> decode(const Json& value);
};

template <>
struct Codec<StashChangedEvent> {
    static Result<Json> encode(const StashChangedEvent& value);
    static Result<StashChangedEvent> decode(const Json& value);
};

template <>
struct Codec<StatusEvent> {
    static Result<Json> encode(const StatusEvent& value);
    static Result<StatusEvent> decode(const Json& value);
};

template <>
struct Codec<SurfaceExitedEvent> {
    static Result<Json> encode(const SurfaceExitedEvent& value);
    static Result<SurfaceExitedEvent> decode(const Json& value);
};

template <>
struct Codec<SurfaceOutputEvent> {
    static Result<Json> encode(const SurfaceOutputEvent& value);
    static Result<SurfaceOutputEvent> decode(const Json& value);
};

template <>
struct Codec<SurfaceResizeFailedEvent> {
    static Result<Json> encode(const SurfaceResizeFailedEvent& value);
    static Result<SurfaceResizeFailedEvent> decode(const Json& value);
};

template <>
struct Codec<SurfaceResizedEvent> {
    static Result<Json> encode(const SurfaceResizedEvent& value);
    static Result<SurfaceResizedEvent> decode(const Json& value);
};

template <>
struct Codec<TabAddedEvent> {
    static Result<Json> encode(const TabAddedEvent& value);
    static Result<TabAddedEvent> decode(const Json& value);
};

template <>
struct Codec<TabChangedEvent> {
    static Result<Json> encode(const TabChangedEvent& value);
    static Result<TabChangedEvent> decode(const Json& value);
};

template <>
struct Codec<TabClosedEvent> {
    static Result<Json> encode(const TabClosedEvent& value);
    static Result<TabClosedEvent> decode(const Json& value);
};

template <>
struct Codec<TabRenamedEvent> {
    static Result<Json> encode(const TabRenamedEvent& value);
    static Result<TabRenamedEvent> decode(const Json& value);
};

template <>
struct Codec<TerminalClipboardReadEvent> {
    static Result<Json> encode(const TerminalClipboardReadEvent& value);
    static Result<TerminalClipboardReadEvent> decode(const Json& value);
};

template <>
struct Codec<TerminalClipboardReadCancelledEvent> {
    static Result<Json> encode(const TerminalClipboardReadCancelledEvent& value);
    static Result<TerminalClipboardReadCancelledEvent> decode(const Json& value);
};

template <>
struct Codec<TerminalInputUnclaimedEvent> {
    static Result<Json> encode(const TerminalInputUnclaimedEvent& value);
    static Result<TerminalInputUnclaimedEvent> decode(const Json& value);
};

template <>
struct Codec<TerminalReapedEvent> {
    static Result<Json> encode(const TerminalReapedEvent& value);
    static Result<TerminalReapedEvent> decode(const Json& value);
};

template <>
struct Codec<TerminalRegistryChangedEvent> {
    static Result<Json> encode(const TerminalRegistryChangedEvent& value);
    static Result<TerminalRegistryChangedEvent> decode(const Json& value);
};

template <>
struct Codec<TitleChangedEvent> {
    static Result<Json> encode(const TitleChangedEvent& value);
    static Result<TitleChangedEvent> decode(const Json& value);
};

template <>
struct Codec<TreeChangedEvent> {
    static Result<Json> encode(const TreeChangedEvent& value);
    static Result<TreeChangedEvent> decode(const Json& value);
};

template <>
struct Codec<UrlOpenEvent> {
    static Result<Json> encode(const UrlOpenEvent& value);
    static Result<UrlOpenEvent> decode(const Json& value);
};

template <>
struct Codec<VtStateEvent> {
    static Result<Json> encode(const VtStateEvent& value);
    static Result<VtStateEvent> decode(const Json& value);
};

template <>
struct Codec<WindowTitleRequestedEvent> {
    static Result<Json> encode(const WindowTitleRequestedEvent& value);
    static Result<WindowTitleRequestedEvent> decode(const Json& value);
};

template <>
struct Codec<WorkspaceAddedEvent> {
    static Result<Json> encode(const WorkspaceAddedEvent& value);
    static Result<WorkspaceAddedEvent> decode(const Json& value);
};

template <>
struct Codec<WorkspaceChangedEvent> {
    static Result<Json> encode(const WorkspaceChangedEvent& value);
    static Result<WorkspaceChangedEvent> decode(const Json& value);
};

template <>
struct Codec<WorkspaceClosedEvent> {
    static Result<Json> encode(const WorkspaceClosedEvent& value);
    static Result<WorkspaceClosedEvent> decode(const Json& value);
};

template <>
struct Codec<WorkspaceMovedEvent> {
    static Result<Json> encode(const WorkspaceMovedEvent& value);
    static Result<WorkspaceMovedEvent> decode(const Json& value);
};

template <>
struct Codec<WorkspacePresentationChangedEvent> {
    static Result<Json> encode(const WorkspacePresentationChangedEvent& value);
    static Result<WorkspacePresentationChangedEvent> decode(const Json& value);
};

template <>
struct Codec<WorkspaceRenamedEvent> {
    static Result<Json> encode(const WorkspaceRenamedEvent& value);
    static Result<WorkspaceRenamedEvent> decode(const Json& value);
};

template <>
struct Codec<ChiefWorkAgentState> {
    static Result<Json> encode(const ChiefWorkAgentState& value);
    static Result<ChiefWorkAgentState> decode(const Json& value);
};

template <>
struct Codec<ChiefWorkTaskStatus> {
    static Result<Json> encode(const ChiefWorkTaskStatus& value);
    static Result<ChiefWorkTaskStatus> decode(const Json& value);
};

template <>
struct Codec<CopyResultMode> {
    static Result<Json> encode(const CopyResultMode& value);
    static Result<CopyResultMode> decode(const Json& value);
};

template <>
struct Codec<DeclarativeLayoutLeaf> {
    static Result<Json> encode(const DeclarativeLayoutLeaf& value);
    static Result<DeclarativeLayoutLeaf> decode(const Json& value);
};

template <>
struct Codec<DeclarativeLayoutSplit> {
    static Result<Json> encode(const DeclarativeLayoutSplit& value);
    static Result<DeclarativeLayoutSplit> decode(const Json& value);
};

template <>
struct Codec<DeclarativeLayoutStack> {
    static Result<Json> encode(const DeclarativeLayoutStack& value);
    static Result<DeclarativeLayoutStack> decode(const Json& value);
};

template <>
struct Codec<FrontendJournalEventFocus> {
    static Result<Json> encode(const FrontendJournalEventFocus& value);
    static Result<FrontendJournalEventFocus> decode(const Json& value);
};

template <>
struct Codec<FrontendJournalEventResize> {
    static Result<Json> encode(const FrontendJournalEventResize& value);
    static Result<FrontendJournalEventResize> decode(const Json& value);
};

template <>
struct Codec<FrontendJournalEventViewport> {
    static Result<Json> encode(const FrontendJournalEventViewport& value);
    static Result<FrontendJournalEventViewport> decode(const Json& value);
};

template <>
struct Codec<IdMappingKind> {
    static Result<Json> encode(const IdMappingKind& value);
    static Result<IdMappingKind> decode(const Json& value);
};

template <>
struct Codec<LayoutLeaf> {
    static Result<Json> encode(const LayoutLeaf& value);
    static Result<LayoutLeaf> decode(const Json& value);
};

template <>
struct Codec<LayoutSplit> {
    static Result<Json> encode(const LayoutSplit& value);
    static Result<LayoutSplit> decode(const Json& value);
};

template <>
struct Codec<LayoutStack> {
    static Result<Json> encode(const LayoutStack& value);
    static Result<LayoutStack> decode(const Json& value);
};

template <>
struct Codec<SnapshotRequestResultStatus> {
    static Result<Json> encode(const SnapshotRequestResultStatus& value);
    static Result<SnapshotRequestResultStatus> decode(const Json& value);
};

template <>
struct Codec<TabBrowserRenderer> {
    static Result<Json> encode(const TabBrowserRenderer& value);
    static Result<TabBrowserRenderer> decode(const Json& value);
};

template <>
struct Codec<TabBrowserSource> {
    static Result<Json> encode(const TabBrowserSource& value);
    static Result<TabBrowserSource> decode(const Json& value);
};

template <>
struct Codec<TabBrowserStatus> {
    static Result<Json> encode(const TabBrowserStatus& value);
    static Result<TabBrowserStatus> decode(const Json& value);
};

template <>
struct Codec<TabKind> {
    static Result<Json> encode(const TabKind& value);
    static Result<TabKind> decode(const Json& value);
};

template <>
struct Codec<TerminalExitOutcomeExit> {
    static Result<Json> encode(const TerminalExitOutcomeExit& value);
    static Result<TerminalExitOutcomeExit> decode(const Json& value);
};

template <>
struct Codec<TerminalExitOutcomeSignal> {
    static Result<Json> encode(const TerminalExitOutcomeSignal& value);
    static Result<TerminalExitOutcomeSignal> decode(const Json& value);
};

template <>
struct Codec<TerminalExitOutcomeUnknown> {
    static Result<Json> encode(const TerminalExitOutcomeUnknown& value);
    static Result<TerminalExitOutcomeUnknown> decode(const Json& value);
};

template <>
struct Codec<WorkspaceKind> {
    static Result<Json> encode(const WorkspaceKind& value);
    static Result<WorkspaceKind> decode(const Json& value);
};

template <>
struct Codec<WorkspaceFirstTabBrowser> {
    static Result<Json> encode(const WorkspaceFirstTabBrowser& value);
    static Result<WorkspaceFirstTabBrowser> decode(const Json& value);
};

template <>
struct Codec<AttachSurfaceRequestMode> {
    static Result<Json> encode(const AttachSurfaceRequestMode& value);
    static Result<AttachSurfaceRequestMode> decode(const Json& value);
};

template <>
struct Codec<BrowserKeyRequestKind> {
    static Result<Json> encode(const BrowserKeyRequestKind& value);
    static Result<BrowserKeyRequestKind> decode(const Json& value);
};

template <>
struct Codec<BrowserMouseRequestKind> {
    static Result<Json> encode(const BrowserMouseRequestKind& value);
    static Result<BrowserMouseRequestKind> decode(const Json& value);
};

template <>
struct Codec<BrowserMouseGuardedRequestKind> {
    static Result<Json> encode(const BrowserMouseGuardedRequestKind& value);
    static Result<BrowserMouseGuardedRequestKind> decode(const Json& value);
};

template <>
struct Codec<CloudAttachmentUploadResultStored> {
    static Result<Json> encode(const CloudAttachmentUploadResultStored& value);
    static Result<CloudAttachmentUploadResultStored> decode(const Json& value);
};

template <>
struct Codec<ConversationAttachmentUploadResultStored> {
    static Result<Json> encode(const ConversationAttachmentUploadResultStored& value);
    static Result<ConversationAttachmentUploadResultStored> decode(const Json& value);
};

template <>
struct Codec<CopyRequestMode> {
    static Result<Json> encode(const CopyRequestMode& value);
    static Result<CopyRequestMode> decode(const Json& value);
};

template <>
struct Codec<CreateWorkspaceRequestKind> {
    static Result<Json> encode(const CreateWorkspaceRequestKind& value);
    static Result<CreateWorkspaceRequestKind> decode(const Json& value);
};

template <>
struct Codec<IdsRequestKind> {
    static Result<Json> encode(const IdsRequestKind& value);
    static Result<IdsRequestKind> decode(const Json& value);
};

template <>
struct Codec<SubscribeRequestTreeEvents> {
    static Result<Json> encode(const SubscribeRequestTreeEvents& value);
    static Result<SubscribeRequestTreeEvents> decode(const Json& value);
};

template <>
struct Codec<ZoomPaneRequestMode> {
    static Result<Json> encode(const ZoomPaneRequestMode& value);
    static Result<ZoomPaneRequestMode> decode(const Json& value);
};

template <>
struct Codec<AppsCloudMachineEventKind> {
    static Result<Json> encode(const AppsCloudMachineEventKind& value);
    static Result<AppsCloudMachineEventKind> decode(const Json& value);
};

template <>
struct Codec<BrowserStateEventStatus> {
    static Result<Json> encode(const BrowserStateEventStatus& value);
    static Result<BrowserStateEventStatus> decode(const Json& value);
};

template <>
struct Codec<ChiefChangedEventChange> {
    static Result<Json> encode(const ChiefChangedEventChange& value);
    static Result<ChiefChangedEventChange> decode(const Json& value);
};

template <>
struct Codec<ClientAttachedEventTransport> {
    static Result<Json> encode(const ClientAttachedEventTransport& value);
    static Result<ClientAttachedEventTransport> decode(const Json& value);
};

template <>
struct Codec<GraphicsStatusEventKind> {
    static Result<Json> encode(const GraphicsStatusEventKind& value);
    static Result<GraphicsStatusEventKind> decode(const Json& value);
};

template <>
struct Codec<KeybindingsChangedEventOrigin> {
    static Result<Json> encode(const KeybindingsChangedEventOrigin& value);
    static Result<KeybindingsChangedEventOrigin> decode(const Json& value);
};

template <>
struct Codec<SettingsChangedEventOrigin> {
    static Result<Json> encode(const SettingsChangedEventOrigin& value);
    static Result<SettingsChangedEventOrigin> decode(const Json& value);
};

template <>
struct Codec<CloudAttachmentUploadResultStoredPoster> {
    static Result<Json> encode(const CloudAttachmentUploadResultStoredPoster& value);
    static Result<CloudAttachmentUploadResultStoredPoster> decode(const Json& value);
};

template <>
struct Codec<CloudAttachmentUploadResultStoredPreview> {
    static Result<Json> encode(const CloudAttachmentUploadResultStoredPreview& value);
    static Result<CloudAttachmentUploadResultStoredPreview> decode(const Json& value);
};

template <>
struct Codec<ConversationAttachmentUploadResultStoredPoster> {
    static Result<Json> encode(const ConversationAttachmentUploadResultStoredPoster& value);
    static Result<ConversationAttachmentUploadResultStoredPoster> decode(const Json& value);
};

template <>
struct Codec<ConversationAttachmentUploadResultStoredPreview> {
    static Result<Json> encode(const ConversationAttachmentUploadResultStoredPreview& value);
    static Result<ConversationAttachmentUploadResultStoredPreview> decode(const Json& value);
};

}  // namespace cmux::raw
