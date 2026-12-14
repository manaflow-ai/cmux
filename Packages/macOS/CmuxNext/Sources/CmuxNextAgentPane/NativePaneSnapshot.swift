public import AppKit
import CmuxNextPages
import WebKit

/// Captures a pane's native placeholder without copying either chat scroll rail into it.
/// The rail is hidden only for the two compositor frames needed by the snapshot, then restored.
@MainActor
enum NativePaneSnapshot {
    private static let hideRailsScript = """
    const key = "__cmuxNativePaneSnapshotRails";
    const current = globalThis[key];
    if (current) {
        current.depth += 1;
    } else {
        const nodes = [...document.querySelectorAll(".acpmux-minimap, .acpmux-chat-minimap")];
        globalThis[key] = {
            depth: 1,
            nodes: nodes.map((node) => ({ node, visibility: node.style.visibility })),
        };
        for (const node of nodes) node.style.setProperty("visibility", "hidden", "important");
    }
    await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    return true;
    """

    private static let restoreRailsScript = """
    const key = "__cmuxNativePaneSnapshotRails";
    const state = globalThis[key];
    if (!state) return false;
    state.depth -= 1;
    if (state.depth > 0) return true;
    for (const { node, visibility } of state.nodes) {
        if (visibility) node.style.visibility = visibility;
        else node.style.removeProperty("visibility");
    }
    delete globalThis[key];
    return true;
    """

    static func page(_ page: PageWebView) async -> NSImage? {
        let hidden = ((try? await page.callPageScript(hideRailsScript)) as? Bool) == true
        let image = await page.snapshot()
        if hidden { _ = try? await page.callPageScript(restoreRailsScript) }
        return image
    }

    static func webView(_ webView: WKWebView) async -> NSImage? {
        let hidden = ((try? await webView.callAsyncJavaScript(hideRailsScript, arguments: [:], in: nil,
                                                               contentWorld: .page)) as? Bool) == true
        let image = try? await webView.takeSnapshot(configuration: nil)
        if hidden { _ = try? await webView.callAsyncJavaScript(restoreRailsScript, arguments: [:], in: nil,
                                                               contentWorld: .page) }
        return image
    }
}
