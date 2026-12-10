#if os(iOS) && DEBUG
import CmuxMobileArtifacts
import Foundation
import UIKit

/// `-cmux-mobile-demo file-preview`: an `index.html` opened full screen, as a file tapped in a chat
/// opens (Close at the top left; Preview, Source and More at the top right), its page tall and
/// colorful enough to scroll under the bar. Aziz, 2026-12-04, on his phone: "looks like there is
/// liquid glass over liquid glass in the top right toolbar". `FilePreviewToolbarUITests` reads it.
extension DemoDriver {
    /// Launched by `-cmux-mobile-demo` (the UI tests) only: not in `names`, the Developer settings'
    /// demo list, whose one-line set every lane that adds a demo edits.
    nonisolated static let filePreviewNames: Set<String> = ["file-preview"]

    func filePreview() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard var presenter = windows.first(where: \.isKeyWindow)?.rootViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        let file = LocalFile(id: "demo-index", name: "index.html", data: Data(Self.filePreviewHTML.utf8), isImage: false)
        FilePreviewRequest(files: [file], startingAt: file.id).present(from: presenter)
    }

    /// A landing page: a bright hero right under the bar, then sections; tall enough that both the page
    /// and its source (one line per section) scroll under the bar.
    static let filePreviewHTML: String = {
        let cards = [("Workspaces", "#ff9f0a"), ("Agents", "#30d158"), ("Terminal", "#0a84ff"),
                     ("Browser", "#bf5af2"), ("Files", "#ff375f"), ("Chief", "#64d2ff")]
            .map { name, color in
                "<div class=card style=\"background:\(color)\"><h3>\(name)</h3><p>Everything \(name.lowercased()) does on your Mac, from your iPhone.</p></div>"
            }
            .joined(separator: "\n")
        let paragraphs = (1...40).map { index in
            "<h2>Section \(index)</h2><p>cmux keeps every agent, terminal and page of your Mac one tap away. This paragraph is here so the page scrolls under the navigation bar and its controls.</p>"
        }
        .joined(separator: "\n")
        return """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        :root { color-scheme: light dark; }
        body { font: -apple-system-body; margin: 0; line-height: 1.5; }
        .hero { background: linear-gradient(135deg, #ff375f, #ff9f0a 45%, #0a84ff); color: white; padding: 56px 20px 40px; }
        .hero h1 { font-size: 2em; margin: 0 0 8px; }
        main { padding: 8px 20px 40px; }
        .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 12px; margin: 16px 0; }
        .card { border-radius: 16px; padding: 12px 14px; color: white; }
        .card h3 { margin: 0 0 4px; } .card p { margin: 0; font-size: 0.85em; }
        </style></head><body>
        <div class=hero><h1>cmux</h1><p>The terminal for agents, on your Mac and in your pocket.</p></div>
        <main><div class=grid>\(cards)</div>\(paragraphs)</main>
        </body></html>
        """
    }()
}
#endif
