internal import CmuxNextDesignTokens
internal import Foundation

// The flush corner's value rules live in cmux-design-core (`tokens.corner_flush_*`, cmux-tui/crates/cmux-design-core/
// src/tokens/corner_flush.rs). Every request here is settings and tunable values (and the interface scale), a small
// set, so each op runs once per distinct request (`Metrics.memo.core`, a `DesignCore.Cache`) and a layout
// read never crosses the FFI. A fallback (a CCmuxAppFFI pin without the op, in Release) is the pill: `off`, no gap.

nonisolated struct CornerFlushCurrentRequest: Encodable, Hashable, Sendable {
    var compact: Bool
    var gooeyTabs: Bool
    var tunableOverride: CornerFlush?
    var setting: CornerFlush?
    var defaultFits: Bool
}

nonisolated struct CornerFlushCurrentReply: Decodable, Sendable {
    var current: CornerFlush
    var chosen: CornerFlush?
    var isChosen: Bool
}

/// What `tokens.corner_flush_default_fits` reads: the enums' raw values, and whether each override is set.
nonisolated struct CornerFlushDefaultFitsRequest: Encodable, Hashable, Sendable {
    var chromeStyle: String
    var tabBarPosition: String
    var tabBarOrder: String
    var verticalTabs: Bool
    var paddingSet: Bool
    var cornerRadiusSet: Bool
    var cornerPaddingSet: Bool
    var borderSet: Bool
    var borderColorSet: Bool
    var borderWidthSet: Bool
    var separationSet: Bool
    var mainPaneCurvedSet: Bool
    var mainPaneGutterSet: Bool
    var mainPaneCornerRadiusSet: Bool
}

nonisolated struct CornerFlushMetricsRequest: Encodable, Hashable, Sendable {
    var value: CornerFlush
    var scale: CGFloat
    var standardWindowCornerRadius: CGFloat
}

nonisolated struct CornerFlushMetricsReply: Decodable, Sendable {
    var isOn: Bool
    var feetRadius: CGFloat
    var gap: CGFloat
    var cardRadius: CGFloat
    var sidebarGap: CGFloat?
}

nonisolated struct CornerFlushRowFlowsRequest: Encodable, Hashable, Sendable {
    var current: CornerFlush
    var tabShapeRunsIntoCard: Bool
}

nonisolated struct CornerFlushShadeRequest: Encodable, Hashable, Sendable {
    var isDark: Bool
    var shadeDark: Double
    var shadeLight: Double
}

nonisolated struct CornerFlushValueInfo: Decodable, Sendable {
    var value: CornerFlush
    var title: String
}

extension CornerFlush {
    /// What `current`, `chosen` and `isChosen` read, from the settings, the tunable and the density.
    @MainActor static var currentRequest: CornerFlushCurrentRequest {
        CornerFlushCurrentRequest(
            compact: !DesignSettings.shared.chromeStyle.drawsShell && Metrics.density == .compact,
            gooeyTabs: DesignSettings.shared.gooeyTabs.isOn,
            tunableOverride: tunable.override, setting: DesignSettings.shared.cornerFlush, defaultFits: defaultFits)
    }

    /// What `defaultFits` reads: the stock chrome's settings and the main pane's Debug Settings overrides.
    @MainActor static var defaultFitsRequest: CornerFlushDefaultFitsRequest {
        let design = DesignSettings.shared
        let chrome = design.paneChrome
        return CornerFlushDefaultFitsRequest(
            chromeStyle: design.chromeStyle.rawValue, tabBarPosition: design.tabBarPosition.rawValue,
            tabBarOrder: design.tabBarOrder.rawValue, verticalTabs: design.verticalTabs,
            paddingSet: chrome.padding != nil, cornerRadiusSet: chrome.cornerRadius != nil,
            cornerPaddingSet: chrome.cornerPadding != nil, borderSet: chrome.border != nil,
            borderColorSet: chrome.borderColor != nil, borderWidthSet: chrome.borderWidth != nil,
            separationSet: chrome.separation != nil,
            mainPaneCurvedSet: ChromeTunables.mainPaneCurved.override != nil,
            mainPaneGutterSet: ChromeTunables.mainPaneGutter.override != nil,
            mainPaneCornerRadiusSet: ChromeTunables.mainPaneCornerRadius.override != nil)
    }

    /// This value's metrics at the live interface scale and the titled window's corner.
    @MainActor var metrics: CornerFlushMetricsReply {
        Metrics.memo.core.value("tokens.corner_flush_metrics", CornerFlushMetricsRequest(
            value: self, scale: Metrics.scale(1), standardWindowCornerRadius: Metrics.standardWindowCornerRadius),
            as: CornerFlushMetricsReply.self, else: CornerFlushMetricsReply(isOn: false, feetRadius: 0, gap: 0, cardRadius: 0))
    }
}

extension CornerFlush {
    @MainActor static var currentReply: CornerFlushCurrentReply {
        Metrics.memo.core.value("tokens.corner_flush_current", currentRequest, as: CornerFlushCurrentReply.self,
                                else: CornerFlushCurrentReply(current: .off, isChosen: false))
    }
}
