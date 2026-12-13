import Foundation

extension DevSwitch {
    /// Which design system the key screens draw with (CmuxMobileDesign `CmuxMobileBrand` reads it):
    /// today's look, or the Prompt brand (the cmux chevron where you type, the block cursor where an
    /// agent is alive; design/ios-design-system.md in cmux-next-ios). Workspaces, the agent chat, its
    /// composer and + menu, and Settings follow it live.
    public static let designBrand = DevSwitch("design.brand", title: "Design System", default: "today", [
        "today": "Today", "prompt": "Prompt (cmux brand)",
    ])
}
