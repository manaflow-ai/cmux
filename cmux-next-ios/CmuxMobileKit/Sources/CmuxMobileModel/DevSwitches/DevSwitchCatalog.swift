import Foundation

// How to add a switch: declare it in its own `DevSwitch+<Name>.swift` beside this file
// (`extension DevSwitch { public static let myFeature = DevSwitch("area.name", ...) }`, the literal
// form `scripts/switch.sh` reads), then add one `.myFeature,` line at the end of the list below.
// This file merges with the repo's insertions driver (.gitattributes, cmux-insertions-v1): two lanes
// that each append a line both keep theirs instead of conflicting. tests/test_ios_registry_files.py
// checks every declaration is listed exactly once.
extension DevSwitches {
    /// The catalog's switches in picker order (``DevSwitches/all``).
    static let catalog: [DevSwitch] = [
        .shellToolbarPlacement,
        .tabsHistory,
        .tabsLiveNeighbors,
        .tabsNewTabMenu,
        .tabsNewTabNow,
        .tabsQuickSlide,
        .billingEnabled,
        // The Feed tab, its routes and its loads (FeedGate): hidden by default; release builds ignore the switch.
        // Declared in FeedGate.swift, which reads its own default; `switch.sh` lists only literal switches.
        FeedGate.devSwitch,
        .chatGallery,
        .workspacesLiveStructure,
        .debugLinkOverlay,
        .uiSpinner,
        .uiSpinnerPage,
        .uiSpinnerInline,
        .uiSpinnerButton,
        .uiSpinnerThinking,
        .uiSpinnerConnecting,
        .stressMockAgents,
        .featuresScreenSharing,
        .featuresClaudeTeams,
        .featuresCodexTeams,
        .featuresChiefCalls,
        .featuresWebrtcTransport,
        .featuresMatchMacTheme,
        .featuresLongPressMenus,
        .tabsQuickSlideLanding,
        .featuresVoice,
        .browserKeybar,
        .telemetryUplink,
        .chatTelegram,
        .perfDashboard,
        .chatList,
        .chatPace,
        .perfMonitor,
        .workspacesFirstList,
        .workspacesPaging,
        .workspacesFastScrollHold,
        .workspacesLiveCopies,
        .workspacesLiveCull,
        .workspacesRowDisk,
        .workspacesRowWindow,
        .tabsContentPaging,
        .onboardingPermissions,
        .paletteStyle,
        .workspacesKnob,
        .conversationKnob,
        .tabsPageMenu,
        .chatJumpTop,
        .debugCaretTrace,
        .chatIndicator,
        .tabsHiddenPause,
        .workspacesDeflate,
        .workspacesOmitEmpty,
        .workspacesSlim,
        .chatPagesAhead,
        .terminalDeflateStream,
        .chatStackStill,
        .composeIcons,
        .composeGlyphs,
        .tabsWorkspacesIcon,
        .tabsChiefMark,
        .tabsInterruptPaging,
        .tabsPagingSurface,
        .tabsBarNavigator,
    ]
}
