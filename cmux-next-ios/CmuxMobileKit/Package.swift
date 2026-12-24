// swift-tools-version: 6.2

import Foundation
import PackageDescription

// CmuxMobileKit: every module of the cmux-next-ios app. See ../PLAN.md.
let package = Package(
    name: "CmuxMobileKit",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "CmuxMobileShell", targets: ["CmuxMobileShell"]),
        .library(name: "CmuxMobileModel", targets: ["CmuxMobileModel"]),
        .library(name: "CmuxMobileDesign", targets: ["CmuxMobileDesign"]),
        .library(name: "CmuxMobileListKit", targets: ["CmuxMobileListKit"]),
        .library(name: "CmuxMobileTransport", targets: ["CmuxMobileTransport"]),
        .library(name: "CmuxMobileMarkdown", targets: ["CmuxMobileMarkdown"]),
        .library(name: "CmuxMobileDiff", targets: ["CmuxMobileDiff"]),
        .library(name: "CmuxMobileAgentChat", targets: ["CmuxMobileAgentChat"]),
        .library(name: "CmuxMobileFeed", targets: ["CmuxMobileFeed"]),
        .library(name: "CmuxMobileAuth", targets: ["CmuxMobileAuth"]),
        .library(name: "CmuxMobileOnboarding", targets: ["CmuxMobileOnboarding"]),
        .library(name: "CmuxMobileSettings", targets: ["CmuxMobileSettings"]),
        .library(name: "CmuxMobileWorkspaces", targets: ["CmuxMobileWorkspaces"]),
        .library(name: "CmuxMobileChief", targets: ["CmuxMobileChief"]),
        .library(name: "CmuxMobileTerminal", targets: ["CmuxMobileTerminal"]),
        .library(name: "CmuxMobileLive", targets: ["CmuxMobileLive"]),
        .library(name: "CmuxMobileArtifacts", targets: ["CmuxMobileArtifacts"]),
        .library(name: "CmuxMobileBrowserStream", targets: ["CmuxMobileBrowserStream"]),
        .library(name: "CmuxMobileVoice", targets: ["CmuxMobileVoice"]),
        .library(name: "CmuxMobileRealtime", targets: ["CmuxMobileRealtime"]),
        .library(name: "CmuxMobileNotifications", targets: ["CmuxMobileNotifications"]),
        .library(name: "CmuxMobileShare", targets: ["CmuxMobileShare"]),
        .library(name: "CmuxMobileShareUI", targets: ["CmuxMobileShareUI"]),
        .library(name: "CmuxMobileScreenSharing", targets: ["CmuxMobileScreenSharing"]),
        .library(name: "CmuxMobileResources", targets: ["CmuxMobileResources"]),
        .library(name: "CmuxMobileSentry", targets: ["CmuxMobileSentry"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Shared/CmuxEgress"),
        .package(path: "../../Packages/Shared/CmuxGhosttyKit"),
        .package(path: "../../Packages/Shared/CmuxAgentQuestion"),
        // A message's preview words (MessagePreview), shared with the Mac's Home.
        .package(path: "../../Packages/Shared/CmuxHomeCore"),
        // Shared Stack Auth runtime (used as-is; do not modify from here).
        .package(path: "../../Packages/Shared/CmuxAuthRuntime"),
        // Connectivity observability: verbose for the cmux team, sampled for everyone.
        .package(path: "../../Packages/Shared/CmuxConnectivityTelemetry"),
        // Crashes, app hangs and out-of-memory terminations to Sentry (static on iOS; docs/OBSERVABILITY.md).
        .package(path: "../../Packages/Shared/CmuxSentryTelemetry"),
        // The record shape, LatencyRecorder and FeatureUsage every observability lane writes through
        // (docs/OBSERVABILITY.md).
        .package(path: "../../Packages/Shared/CmuxTelemetryUplink"),
        // Latency and quality of the feature surfaces (RPC, terminal, streams, transfers, push open).
        .package(path: "../../Packages/Shared/CmuxSurfaceLatency"),
        .package(path: "../../Packages/Shared/CMUXAuthCore"),
        .package(path: "../../vendor/stack-auth-swift-sdk-prerelease"),
        // Safari-style tabs (workspaces) and the Messages-style conversation (Chief).
        .package(path: "../../Packages/iOS/CmuxTabsKit"),
        // Shared composer and keyboard support from the classic app, used as-is.
        .package(path: "../../Packages/iOS/CmuxMobileSupport"),
        .package(path: "../../Packages/iOS/CmuxConversation"),
        // App Store plans (StoreKit 2, server-verified by cmux.com), shared with the classic app.
        .package(path: "../../Packages/iOS/CmuxMobileBilling"),
        // The agents' brand marks (Claude, Codex), shared with the Mac app.
        .package(path: "../../Packages/Shared/CmuxAgentBrands"),
        // The Action Button call flow (plans/cmux-next/ios-action-button-DESIGN.md).
        .package(path: "../../Packages/Shared/CmuxChiefVoiceCore"),
        // Screen Sharing: this iPhone as a device of the device hub, and the Mac screen viewer
        // (CmuxScreenKit, over CmuxVNCWebRTC, which also provides the app's one WebRTC.framework).
        .package(path: "../../Packages/Shared/CmuxDeviceHub"),
        .package(path: "../../Packages/Shared/CmuxScreenKit"),
        .package(path: "../../Packages/Shared/CmuxVNCWebRTC"),
        // The one spinner, on the period every cmux spinner turns at (shared with the web pages and the Mac).
        .package(path: "../../Packages/Shared/CmuxSpinner"),
        // The one Chief list rule, shared with the Mac's Home.
        .package(path: "../../Packages/Shared/CmuxChiefList"),
        // The Mac chrome's colors from a terminal theme (ThemeTokens.derive): the phone derives the
        // same palette from the theme its Mac sends, or from its cached copy offline (ask-87d30da8e5).
        .package(path: "../../Packages/Shared/CmuxTheme"),
        // The list fixtures, live-update script and bench record the Workspaces list bench shares with the Mac
        // sidebar's and the Metal list's (WorkspacesListBench, DEBUG).
        .package(path: "../../Packages/Shared/CmuxMetalList"),
    ],
    targets: [
        // The small shared list kit (cmux-next-ios/docs/infinite-lists.md): window math, the anchor ledger
        // and read-ahead sizing. Foundation only; it draws nothing.
        .target(name: "CmuxMobileListKit"),
        // CmuxMobileSupport: RefreshPacer, the minimum turn every pull to refresh shares.
        .target(name: "CmuxMobileDesign", dependencies: [
            "CmuxMobileListKit",
            .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
            .product(name: "CmuxSpinner", package: "CmuxSpinner"),
            .product(name: "CmuxTheme", package: "CmuxTheme"),
        ], resources: [.process("Resources")]),
        // Push payloads, notification buttons, the App Group outbox and chat
        // snapshots: Foundation and UserNotifications only, so the notification
        // extensions link it without the app's modules (verify/rich-push.md).
        .target(name: "CmuxMobileNotifications"),
        // The Share extension's handoff (cmux-next-ios/verify/share-extension.md): the destinations
        // snapshot, the inbox of shares and the recents in the App Group. Foundation only, so the
        // extension links it without the app's modules.
        .target(name: "CmuxMobileShare", dependencies: ["CmuxMobileNotifications"]),
        // The Share extension's sheet (SwiftUI, system type and colors), shown by the extension and,
        // in DEBUG builds, by the app's share preview (cmux-dev://share-preview).
        .target(name: "CmuxMobileShareUI", dependencies: ["CmuxMobileShare", .product(name: "CmuxSpinner", package: "CmuxSpinner")], resources: [.process("Resources")]),
        // CMUXAuthCore: CMUXBuildSpace, the dev build's X-Cmux-Build-Space header.
        .target(name: "CmuxMobileModel", dependencies: [.product(name: "CmuxEgress", package: "CmuxEgress"), .product(name: "CMUXAuthCore", package: "CMUXAuthCore"), .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink")], resources: [.process("Resources")]),
        .binaryTarget(name: "CmuxMobileLinkFFIFFI", path: "Frameworks/CmuxMobileLinkFFI.xcframework"),
        .target(
            name: "CmuxMobileLinkFFI",
            dependencies: [.target(name: "CmuxMobileLinkFFIFFI", condition: .when(platforms: [.iOS]))],
            path: "Sources/CmuxMobileLinkFFI",
            // uniffi's generated Swift is not Swift 6 concurrency-clean.
            swiftSettings: [.swiftLanguageMode(.v5)],
            // CFNetwork: the system's proxy settings and PAC (cmux-mobile-link egress/apple.rs).
            linkerSettings: [.linkedFramework("Security"), .linkedFramework("SystemConfiguration"), .linkedFramework("CFNetwork")]
        ),
        // Resources: the link errors' standalone lines (LinkError.displayLine) in every locale.
        .target(name: "CmuxMobileTransport", dependencies: [
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
            .product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"),
            // The session timeline (SessionTimeline): link, channel and request steps.
            .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
        ], resources: [.process("Resources")]),
        // Markdown: native block renderer for transcripts, WKWebView renderer (pooled) for the Feed and math.
        .target(name: "CmuxMobileMarkdown", dependencies: ["CmuxMobileDesign", "CmuxMobileModel"], resources: [.copy("Resources/web")]),
        // Diff model (line + word diff, unified parser) and the GitHub-mobile-style viewer.
        .target(name: "CmuxMobileDiff", dependencies: ["CmuxMobileDesign"]),
        // Session artifacts: the reference model and extractor, sources (mock, inline, the Mac's `file`
        // link service), the browser and previews. Shared by the terminal and agent sessions.
        .target(name: "CmuxMobileArtifacts", dependencies: [.product(name: "CmuxSpinner", package: "CmuxSpinner"), .product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"), .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"), "CmuxMobileDesign", "CmuxMobileTransport", "CmuxMobileRealtime",
            // Every video the previews play: a large one streams in byte ranges over the link.
            .product(name: "CmuxStreamingVideo", package: "CmuxConversation"),
            // MenuBuildProbe: the rows' hold menus.
            .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS]))]),
        // ACP agent session model, AgentSessionSource (mock now, acpmux over the link later), chat screen.
        .target(name: "CmuxMobileAgentChat", dependencies: [
            .product(name: "CmuxSpinner", package: "CmuxSpinner"),
            "CmuxMobileDesign", "CmuxMobileModel", "CmuxMobileMarkdown", "CmuxMobileDiff", "CmuxMobileArtifacts", "CmuxMobileTransport",
            "CmuxMobileRealtime",
            .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
            .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
        ], resources: [.process("Resources")]),
        .target(name: "CmuxMobileFeed", dependencies: [
            .product(name: "CmuxSpinner", package: "CmuxSpinner"),
            "CmuxMobileDesign", "CmuxMobileModel", "CmuxMobileMarkdown", "CmuxMobileAgentChat",
            .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
            // MenuSnapshot: the Filter menu's workspace toggles hold still under a busy Mac.
            .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
        ]),
        .target(
            name: "CmuxMobileAuth",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxMobileModel",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
                .product(name: "CmuxAuthRuntime", package: "CmuxAuthRuntime"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxMobileBilling", package: "CmuxMobileBilling"),
                .product(name: "StackAuth", package: "stack-auth-swift-sdk-prerelease"),
            ]
        ),
        .target(
            name: "CmuxMobileOnboarding",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxMobileAuth",
                "CmuxMobileDesign",
                "CmuxMobileModel",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxSpinner", package: "CmuxSpinner"),
                .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            ],
            resources: [.process("Resources")]
        ),
        .target(name: "CmuxMobileSettings", dependencies: [.product(name: "CmuxSpinner", package: "CmuxSpinner"), "CmuxMobileDesign", "CmuxMobileModel", "CmuxMobileAuth", "CmuxMobileOnboarding", "CmuxMobileRealtime", "CmuxMobileScreenSharing", .product(name: "CmuxMobileBillingUI", package: "CmuxMobileBilling", condition: .when(platforms: [.iOS])), .product(name: "CmuxConnectivityTelemetry", package: "CmuxConnectivityTelemetry"), .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink")], resources: [.process("Resources")]),
        // Streamed browser tabs: a Mac browser page as H.264 video over the link's
        // `browser` service (VideoToolbox decode, rb input, rb.page chrome).
        .target(name: "CmuxMobileBrowserStream", dependencies: [.product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"), "CmuxMobileDesign", "CmuxMobileModel", "CmuxMobileTransport", "CmuxMobileRealtime"]),
        // Workspaces list and the per-workspace TabsKit navigation (last tab first).
        .target(name: "CmuxMobileWorkspaces", dependencies: [
            .product(name: "CmuxSpinner", package: "CmuxSpinner"),
            // The Workspaces list drawn with Metal behind `devswitch.workspaces.metal` / CMUX_METAL_LIST=1.
            .product(name: "CmuxMetalList", package: "CmuxMetalList"),
            .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            "CmuxMobileDesign", "CmuxMobileModel", "CmuxMobileAgentChat", "CmuxMobileBrowserStream",
            // A Mac file's page reads the Mac's files over the link (MacFileReading).
            "CmuxMobileArtifacts",
            // The + menu's Screen Sharing: the account's Macs and the viewer.
            "CmuxMobileScreenSharing",
            .product(name: "CmuxTabsKit", package: "CmuxTabsKit"),
            .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            // Toggle Terminal and Chat: which faces a tab offers and what a tap does are Rust's.
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
        ], resources: [.process("Resources")]),
        // Home: the Messages-style conversation list and the Chief chat over CmuxConversation.
        // CmuxMobileBrowserStream: the info page's Computer card streams a Cloud machine's screen.
        .target(name: "CmuxMobileChief", dependencies: [
            .product(name: "CmuxEgress", package: "CmuxEgress"),
            .product(name: "CmuxSpinner", package: "CmuxSpinner"),
            .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            .product(name: "CmuxChiefList", package: "CmuxChiefList"),
            "CmuxMobileDesign", "CmuxMobileModel", "CmuxMobileTransport", "CmuxMobileAgentChat", "CmuxMobileMarkdown", "CmuxMobileArtifacts", "CmuxMobileNotifications",
            "CmuxMobileBrowserStream",
            .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
            .product(name: "CmuxConversationCore", package: "CmuxConversation"),
            .product(name: "CmuxConversationUI", package: "CmuxConversation", condition: .when(platforms: [.iOS])),
            .product(name: "CmuxStreamingVideo", package: "CmuxConversation"),
            .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
            .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
            .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
            // Chief's send outbox (ChiefSendOutbox): when a send waits, resends or is Not Delivered is Rust's.
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
        ], resources: [.process("Resources")]),
        // Live data: device registry, presence, the Mac link state machine, the
        // daemon tree, acpmux chats, Feed events and Chief over the link.
        .target(name: "CmuxMobileLive", dependencies: [
            .product(name: "CmuxEgress", package: "CmuxEgress"),
            "CmuxMobileDesign", "CmuxMobileModel", "CmuxMobileTransport", "CmuxMobileAgentChat", "CmuxMobileArtifacts", "CmuxMobileFeed", "CmuxMobileChief", "CmuxMobileTerminal",
            "CmuxMobileBrowserStream", "CmuxMobileNotifications",
            // The classic app's leftovers after an update (ClassicLeftovers): the plan is Rust's.
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
            .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
            .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            .product(name: "CmuxConnectivityTelemetry", package: "CmuxConnectivityTelemetry"),
            .product(name: "CmuxConversationCore", package: "CmuxConversation"),
            .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
            .product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"),
        ]),
        .target(
            name: "CmuxMobileTerminal",
            // libghostty ships for iOS only here; macOS `swift test` builds the
            // portable parts (session, detector, extractor, input) without it.
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxMobileArtifacts",
                "CmuxMobileDesign",
                "CmuxMobileRealtime",
                "CmuxMobileTransport",
                .product(name: "CmuxGhosttyKit", package: "CmuxGhosttyKit", condition: .when(platforms: [.iOS])),
                .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
                .product(name: "CmuxSpinner", package: "CmuxSpinner"),
                .product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"),
                // Predictive local echo: the shared Rust engine (cmux-terminal-prediction).
                .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
            ]
        ),
        // Live Chief calls and agent voice mode, portable part: the Realtime API's events and session
        // configs, the call's and voice mode's state machines, the speech filter and tools, the OpenAI key in the Keychain (Foundation and Security only).
        .target(name: "CmuxMobileRealtime", dependencies: [.product(name: "CmuxEgress", package: "CmuxEgress")]),
        // Screen Sharing (Settings → Screen Sharing): the account's Macs from the device hub,
        // the approval flow and the full-screen viewer (CmuxScreenKitUI) of a Mac's screen.
        .target(name: "CmuxMobileScreenSharing", dependencies: [
            .product(name: "CmuxSpinner", package: "CmuxSpinner"),
            .product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"),
            "CmuxMobileDesign", "CmuxMobileModel",
            .product(name: "CmuxDeviceHub", package: "CmuxDeviceHub"),
            .product(name: "CmuxScreenKit", package: "CmuxScreenKit", condition: .when(platforms: [.iOS])),
            .product(name: "CmuxScreenKitUI", package: "CmuxScreenKit", condition: .when(platforms: [.iOS])),
            // The RFB handshake's rules (ScreenSharingVNCRules): cmux-vnc's `vnc_json`.
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
        ]),
        // Sentry for the phone: the start policy (who, which build), the options and the connectivity
        // breadcrumbs. Apple only: the Linux projection leaves it out with every other target it does not list.
        .target(name: "CmuxMobileSentry", dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
            .product(name: "CmuxConnectivityTelemetry", package: "CmuxConnectivityTelemetry"),
            .product(name: "CmuxSentryReporting", package: "CmuxSentryTelemetry"),
            .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
        ]),
        // Chief calls: the Action Button voice note (recorder, on-device transcriber, delivery to Chief)
        // and the live call (WebRTC link to the Realtime API, call screen, Chief's tools).
        .target(
            name: "CmuxMobileVoice",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxMobileChief",
                "CmuxMobileDesign",
                "CmuxMobileModel",
                "CmuxMobileRealtime",
                .product(name: "CmuxChiefVoiceCore", package: "CmuxChiefVoiceCore"),
                .product(name: "CmuxConversationCore", package: "CmuxConversation"),
                .product(name: "CmuxSpinner", package: "CmuxSpinner"),
                .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
                // The process's libwebrtc field trials (WebRTCFieldTrials), set before the call's factory.
                .product(name: "CmuxVNCWebRTC", package: "CmuxVNCWebRTC", condition: .when(platforms: [.iOS])),
                // libwebrtc for live Chief calls: CmuxVNCWebRTC's, the one build the app links.
                .product(name: "WebRTC", package: "CmuxVNCWebRTC", condition: .when(platforms: [.iOS])),
            ],
            resources: [.process("Resources")]
        ),
        .target(
            name: "CmuxMobileShell",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxMobileAgentChat",
                "CmuxMobileAuth",
                "CmuxMobileBrowserStream",
                "CmuxMobileChief",
                "CmuxMobileDesign",
                "CmuxMobileFeed",
                "CmuxMobileLive",
                "CmuxMobileModel",
                "CmuxMobileNotifications",
                "CmuxMobileOnboarding",
                "CmuxMobileRealtime",
                "CmuxMobileScreenSharing",
                "CmuxMobileSentry",
                "CmuxMobileSettings",
                "CmuxMobileShare",
                "CmuxMobileShareUI",
                "CmuxMobileTerminal",
                "CmuxMobileTransport",
                "CmuxMobileVoice",
                "CmuxMobileWorkspaces",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
                .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
                .product(name: "CmuxConnectivityTelemetry", package: "CmuxConnectivityTelemetry"),
                // A share to Chief: its message types and the video preparation (ShareDeliveries).
                .product(name: "CmuxConversationCore", package: "CmuxConversation"),
                .product(name: "CmuxConversationUI", package: "CmuxConversation", condition: .when(platforms: [.iOS])),
                .product(name: "CmuxDeviceHub", package: "CmuxDeviceHub"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxMobileBilling", package: "CmuxMobileBilling"),
                .product(name: "CmuxMetalListCore", package: "CmuxMetalList"),
                .product(name: "CmuxMobileBillingUI", package: "CmuxMobileBilling", condition: .when(platforms: [.iOS])),
                .product(name: "CmuxDeviceHub", package: "CmuxDeviceHub"),
                .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
                .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
                .product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"),
                .product(name: "CmuxConnectivityTelemetry", package: "CmuxConnectivityTelemetry"),
                .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            ]
        ),
        // Memory, thermal, power and disk samples, the unclean-exit sentinel and MetricKit's daily aggregates, as
        // telemetry records (docs/OBSERVABILITY.md, "Resources"). Foundation only; MetricKit and UIKit sit behind
        // `#if os(iOS)`. Not in the Linux projection: the uplink package imports `os`.
        .target(name: "CmuxMobileResources", dependencies: [.product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink")]),
        .testTarget(name: "CmuxMobileResourcesTests", dependencies: [
            "CmuxMobileResources",
            .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
        ]),
        .testTarget(name: "CmuxMobileSentryTests", dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
            "CmuxMobileSentry",
            .product(name: "CmuxConnectivityTelemetry", package: "CmuxConnectivityTelemetry"),
            .product(name: "CmuxSentryReporting", package: "CmuxSentryTelemetry"),
            .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
        ]),
        .testTarget(name: "CmuxMobileListKitTests", dependencies: ["CmuxMobileListKit"]),
        .testTarget(name: "CmuxMobileRealtimeTests", dependencies: ["CmuxMobileRealtime"]),
        .testTarget(name: "CmuxMobileVoiceTests", dependencies: [
            "CmuxMobileVoice", "CmuxMobileChief", "CmuxMobileModel",
            .product(name: "CmuxConversationCore", package: "CmuxConversation"),
        ]),
        .testTarget(name: "CmuxMobileScreenSharingTests", dependencies: [
            "CmuxMobileScreenSharing", "CmuxMobileDesign",
            .product(name: "CmuxDeviceHub", package: "CmuxDeviceHub"),
            .product(name: "CmuxScreenKit", package: "CmuxScreenKit", condition: .when(platforms: [.iOS])),
            // The tip CmuxScreenKit is a C ABI over Rust whose symbols ship in the link FFI.
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
        ]),
        .testTarget(name: "CmuxMobileModelTests", dependencies: ["CmuxMobileModel", .product(name: "CMUXAuthCore", package: "CMUXAuthCore"), .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink")]),
        .testTarget(name: "CmuxMobileAuthTests", dependencies: [
            "CmuxMobileAuth", .product(name: "CmuxAuthRuntime", package: "CmuxAuthRuntime"),
        ]),
        .testTarget(name: "CmuxMobileNotificationsTests", dependencies: ["CmuxMobileNotifications"]),
        .testTarget(name: "CmuxMobileShareTests", dependencies: ["CmuxMobileShare", "CmuxMobileShareUI"]),
        .testTarget(name: "CmuxMobileTransportTests", dependencies: ["CmuxMobileTransport", .product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"), .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink")]),
        .testTarget(name: "CmuxMobileAgentChatTests", dependencies: ["CmuxMobileAgentChat", "CmuxMobileDiff", "CmuxMobileMarkdown", "CmuxMobileArtifacts", "CmuxMobileDesign", "CmuxMobileTransport", "CmuxMobileRealtime", .product(name: "CmuxStreamingVideo", package: "CmuxConversation"), .product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"), .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"), .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS]))]),
        .testTarget(name: "CmuxMobileTerminalTests", dependencies: [
            "CmuxMobileTerminal", "CmuxMobileDesign",
            .product(name: "CmuxGhosttyKit", package: "CmuxGhosttyKit", condition: .when(platforms: [.iOS])),
        ]),
        .testTarget(name: "CmuxMobileBrowserStreamTests", dependencies: ["CmuxMobileBrowserStream", "CmuxMobileTransport"]),
        .testTarget(name: "CmuxMobileWorkspacesTests", dependencies: [
            "CmuxMobileWorkspaces", "CmuxMobileModel", "CmuxMobileAgentChat", "CmuxMobileDesign", "CmuxMobileBrowserStream", "CmuxMobileTransport",
            .product(name: "CmuxMetalList", package: "CmuxMetalList"),
            "CmuxMobileArtifacts",
            // ShareComposerParityTests: the Share extension's composer against the inline composer.
            "CmuxMobileShareUI",
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
            .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
        ], resources: [
            // Mac file pages and everything they load (MacFilePageCorpusTests).
            .copy("Fixtures/LocalFiles"),
        ]),
        .testTarget(name: "CmuxMobileLiveTests", dependencies: [
            "CmuxMobileLive", "CmuxMobileChief", "CmuxMobileNotifications", "CmuxMobileTransport", "CmuxMobileModel", "CmuxMobileAgentChat", "CmuxMobileFeed", "CmuxMobileTerminal", "CmuxMobileDesign", "CmuxMobileMarkdown",
            // NewWorkspaceToolbarButtonTests: the Workspaces list's toolbar on screen.
            "CmuxMobileWorkspaces",
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
            // FeedFilterMenuStillTests: MenuBuildProbe.
            .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
            // NewChatTrioTests: the trio's placeholder.
            .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
            .product(name: "CmuxConnectivityTelemetry", package: "CmuxConnectivityTelemetry"),
            .product(name: "CmuxConversationCore", package: "CmuxConversation"),
            .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
            .product(name: "CmuxSurfaceLatency", package: "CmuxSurfaceLatency"),
            .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
        ]),
        // The instant-list perf bench (small vs god fixtures, budgets and the 1.2x rule):
        // cmux-next-ios/design/instant-perf.md. CI runs it on its own, after the other tests.
        .testTarget(name: "CmuxMobileInstantPerfTests", dependencies: [
            "CmuxMobileChief", "CmuxMobileLive", "CmuxMobileAgentChat", "CmuxMobileTransport",
            "CmuxMobileModel", "CmuxMobileWorkspaces",
            // terminal_chat_swap: the Rust decision is inside the timed swap.
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
        ]),
        .testTarget(name: "CmuxMobileSettingsTests", dependencies: ["CmuxMobileSettings", .product(name: "CmuxConnectivityTelemetry", package: "CmuxConnectivityTelemetry"), .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink")]),
        .testTarget(name: "CmuxMobileShellTests", dependencies: ["CmuxMobileShell", "CmuxMobileAuth", "CmuxMobileNotifications", "CmuxMobileModel", "CmuxMobileLive", "CmuxMobileDesign", "CmuxMobileFeed", .product(name: "CmuxMetalListCore", package: "CmuxMetalList"), .product(name: "CmuxEgress", package: "CmuxEgress"), .product(name: "CmuxTheme", package: "CmuxTheme")]),
        .testTarget(name: "CmuxMobileOnboardingTests", dependencies: ["CmuxMobileOnboarding", "CmuxMobileDesign"]),
        .testTarget(name: "CmuxMobileChiefTests", dependencies: [
            "CmuxMobileChief", "CmuxMobileTransport", "CmuxMobileModel", "CmuxMobileAgentChat",
            // ChiefAttachmentDiskTests: the kept files Chief's pictures are among.
            "CmuxMobileArtifacts",
            // ChiefTabTests: the design module the Chief screens draw with.
            "CmuxMobileDesign",
            // ChiefSendLinkDropTests: the send outbox's Rust core, linked on iOS only.
            .target(name: "CmuxMobileLinkFFI", condition: .when(platforms: [.iOS])),
            .product(name: "CmuxChiefList", package: "CmuxChiefList"),
            .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
            .product(name: "CmuxConversationCore", package: "CmuxConversation"),
            .product(name: "CmuxConversationUI", package: "CmuxConversation", condition: .when(platforms: [.iOS])),
            // ChiefComposerRelayoutTests: the composer row's geometry.
            .product(name: "CmuxConversationGeometry", package: "CmuxConversation", condition: .when(platforms: [.iOS])),
            .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
            // ChiefTranslationMenuStillTests: MenuBuildProbe.
            .product(name: "CmuxMobileSupport", package: "CmuxMobileSupport", condition: .when(platforms: [.iOS])),
        ]),
    ],
    swiftLanguageModes: [.v6]
)

// A test filter still compiles unrelated suites. Only the Instant list bench
// selects its test targets here. A regular kit run keeps every test target.
if let only = ProcessInfo.processInfo.environment["CMUX_MOBILE_KIT_TEST_TARGETS"], !only.isEmpty {
    let kept = Set(only.split(separator: ",").map { String($0) })
    package.targets.removeAll { $0.type == .test && !kept.contains($0.name) }
}

#if os(Linux)
// The Linux package job (swift-linux-packages.yml, group ios-kit) builds and tests the modules that need no
// UI framework, and no binary target (the gitignored CmuxMobileLinkFFI.xcframework, libghostty, WebRTC).
// Only that job sets CMUX_SWIFTPM_TARGET_LINUX: the fleet reads this manifest on Linux hosts to build for
// iOS and macOS, and keeps the whole package. cmux-next-ios-kit.yml skips these test targets on the Mac.
if ProcessInfo.processInfo.environment["CMUX_SWIFTPM_TARGET_LINUX"] == "1" {
    let linuxModules: Set<String> = [
        "CmuxMobileAuth", "CmuxMobileModel", "CmuxMobileNotifications", "CmuxMobileRealtime", "CmuxMobileShare",
        "CmuxMobileTransport", "CmuxMobileLive", "CmuxMobileWorkspaces",
    ]
    let linuxTests = Set(linuxModules.map { $0 + "Tests" })
    package.products.removeAll { !linuxModules.contains($0.name) }
    package.targets.removeAll { !linuxModules.contains($0.name) && !linuxTests.contains($0.name) }
    for target in package.targets {
        target.dependencies.removeAll {
            if case .targetItem(name: "CmuxMobileLinkFFI", condition: _) = $0 { return true }
            return false
        }
    }
    // CmuxMobileAuth is the iOS-only coordinator and its Apple frameworks, so leave those package
    // products out of the Linux projection instead of making Linux resolve the app's auth graph.
    if let auth = package.targets.first(where: { $0.name == "CmuxMobileAuth" }) {
        auth.dependencies = [
            "CmuxMobileModel",
            .product(name: "StackAuth", package: "stack-auth-swift-sdk-prerelease"),
        ]
    }
    if let authTests = package.targets.first(where: { $0.name == "CmuxMobileAuthTests" }) {
        authTests.dependencies = ["CmuxMobileAuth", "CmuxMobileModel"]
    }
    // The main-thread hang watchdog (Hangs/: Darwin thread suspension, os_unfair_lock, MetricKit) is the
    // app's alone; nothing else in the model uses it, so Linux leaves it and its suite out.
    if let model = package.targets.first(where: { $0.name == "CmuxMobileModel" }) {
        model.exclude += ["Hangs"]
    }
    if let modelTests = package.targets.first(where: { $0.name == "CmuxMobileModelTests" }) {
        modelTests.exclude += ["MainThreadHangWatchdogTests.swift"]
    }
    // Apple SDKs ship the SQLite3 module SQLiteFile.swift imports; Linux takes it from the system library
    // (libsqlite3-dev) through this module map, declared only here.
    package.targets.append(.systemLibrary(name: "SQLite3", path: "Sources/SQLite3Linux"))
    package.targets.first(where: { $0.name == "CmuxMobileModel" })?.dependencies.append("SQLite3")
    // Keep the production connection controller and launch state, without their UI clients.
    // Resolve paths from the manifest, independent of the caller's working directory.
    let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    func project(_ name: String, directory: String, sources: [String], dependencies: [Target.Dependency]) throws {
        guard let target = package.targets.first(where: { $0.name == name }) else { return }
        let entries = try FileManager.default.contentsOfDirectory(atPath: packageRoot.appendingPathComponent(directory).path)
        // The 2026-11-22 tree lacks some files the later Linux shape listed: keep the ones present.
        let present = sources.filter { entries.contains($0) }
        target.exclude = entries.filter { !present.contains($0) }.sorted()
        target.sources = present
        // A projected target's resources (its string catalog) are excluded with the rest.
        target.resources = nil
        target.dependencies = dependencies
    }
    try project("CmuxMobileLive", directory: "Sources/CmuxMobileLive", sources: [
        "ClockInstants.swift", "LinkConnectivityEvents.swift", "LinkController.swift", "LinkMachine.swift",
        "LinkPairingRetry.swift", "LinkServiceFailure.swift", "MacDiscoveryPoll.swift", "PresenceTiming.swift", "ReliabilityLinuxShims.swift",
        "RetryBounds.swift",
    ], dependencies: [
        "CmuxMobileModel", "CmuxMobileTransport",
        .product(name: "CmuxConnectivityTelemetry", package: "CmuxConnectivityTelemetry"),
        .product(name: "CmuxTelemetryUplink", package: "CmuxTelemetryUplink"),
    ])
    try project("CmuxMobileWorkspaces", directory: "Sources/CmuxMobileWorkspaces", sources: [
        "WorkspacesLaunchState.swift",
    ], dependencies: ["CmuxMobileModel"])
    try project("CmuxMobileLiveTests", directory: "Tests/CmuxMobileLiveTests", sources: [
        "AwakeDeadline.swift", "BackgroundDiscoveryTests.swift", "ConnectionContractScenarioTests.swift", "ConnectivityMatrixTests.swift", "LinkRecoveryTests.swift",
        "LinkClockDriver.swift", "LinkTestClock.swift", "TickRandom.swift", "WaitUntil.swift",
        // PairingRetryTests names `LinkPairing` (since the 11-22 tree), which Linux does not compile;
        // it runs on Apple only.
    ], dependencies: ["CmuxMobileLive", "CmuxMobileModel", "CmuxMobileTransport"])
    try project("CmuxMobileWorkspacesTests", directory: "Tests/CmuxMobileWorkspacesTests", sources: [
        "WorkspacesLaunchStateTests.swift",
    ], dependencies: ["CmuxMobileWorkspaces", "CmuxMobileModel"])
    package.dependencies = [
        .package(path: "../../Packages/Shared/CMUXAuthCore"),
        .package(path: "../../Packages/Shared/CmuxConnectivityTelemetry"),
        .package(path: "../../Packages/Shared/CmuxTelemetryUplink"),
        // CmuxMobileTransport and its tests record surface latency through it (run 48191264852:
        // "unknown package 'CmuxSurfaceLatency' in dependencies of target 'CmuxMobileTransport'").
        .package(path: "../../Packages/Shared/CmuxSurfaceLatency"),
        .package(path: "../../Packages/Shared/CmuxEgress"),
        .package(path: "../../vendor/stack-auth-swift-sdk-prerelease"),
        // CryptoKit's API for CmuxMobileNotifications and CmuxMobileTransport's upload hash
        // (`import Crypto` where CryptoKit is absent).
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
    ]
    let cryptoTargets: Set<String> = [
        "CmuxMobileNotifications", "CmuxMobileNotificationsTests", "CmuxMobileTransport", "CmuxMobileTransportTests",
    ]
    for target in package.targets where cryptoTargets.contains(target.name) {
        target.dependencies.append(.product(name: "Crypto", package: "swift-crypto"))
    }
    // RFD 0051 route 2: the Swift binding over the Linux build of the Rust FFI, opt-in so the ios-kit
    // job above is unchanged. rust/scripts/build-linux-ffi.sh builds libcmux_mobile_link_ffi.a,
    // generates the uniffi header into the system-library directory, and sets this. No Apple
    // framework linker settings; the binary target stays the Apple platforms' module.
    // The opt-in graph is only the binding and its test: once CmuxMobileLinkFFI is a Linux module,
    // `#if canImport(CmuxMobileLinkFFI)` turns on in CmuxMobileTransport (FFIMacLink.swift), which
    // does not depend on it there, so building the portable modules alongside would fail.
    if ProcessInfo.processInfo.environment["CMUX_MOBILE_LINK_FFI_LINUX"] == "1" {
        package.products.removeAll()
        package.targets = [
            .systemLibrary(name: "CmuxMobileLinkFFIFFI", path: "Sources/CmuxMobileLinkFFIFFILinux"),
            .target(
                name: "CmuxMobileLinkFFI",
                dependencies: ["CmuxMobileLinkFFIFFI"],
                path: "Sources/CmuxMobileLinkFFI",
                swiftSettings: [.swiftLanguageMode(.v5)]
            ),
            .testTarget(
                name: "CmuxMobileLinkFFILinuxTests",
                dependencies: ["CmuxMobileLinkFFI", .product(name: "Crypto", package: "swift-crypto")],
                path: "Tests/CmuxMobileLinkFFILinuxTests"
            ),
        ]
    }
}
#endif
