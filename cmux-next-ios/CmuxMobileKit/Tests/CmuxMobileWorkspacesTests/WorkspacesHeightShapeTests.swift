#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces list's height shape (``WorkspacesListEntry/heightShape(_:)``): the list
/// gives a row never shown the height its shape's first row measured, so every row of one shape must
/// draw at one height. Rows that differ in title, branch, folder, Mac, status and glow but share a
/// shape draw at the same height; one-line and two-line rows differ in shape and in height; other
/// items and accessibility sizes have no shape.
@MainActor @Suite struct WorkspacesHeightShapeTests {
    private static let date = Date(timeIntervalSince1970: 1_000_000)

    private func model(_ title: String, branch: String? = nil, directory: String = "", icon: String? = nil,
                       status: WorkspaceStatus = .idle, macName: String? = nil, compact: Bool = false,
                       glows: Bool = false) -> WorkspaceRowModel {
        let ws = Workspace(id: "ws-\(title)", macID: "mac-1", title: title, directory: directory, branch: branch,
                           tabs: [], lastActivityAt: Self.date, icon: icon)
        return WorkspaceRowModel(workspace: ws, status: status, macName: macName, isStale: false, tracksMacData: false,
                                 canManage: true, canArrange: true, canDuplicate: true, canMoveUp: false,
                                 canMoveDown: false, compact: compact, glows: glows)
    }

    private func shape(_ model: WorkspaceRowModel, _ size: UIContentSizeCategory = .large) -> AnyHashable? {
        WorkspacesListEntry(id: "row.\(model.workspace.id)", section: "recent", kind: .row(model)).heightShape(size)
    }

    /// The row as the list draws it (``WorkspaceListRow``'s ``WorkspaceRow``), at a phone's width.
    private func height(_ model: WorkspaceRowModel, _ type: DynamicTypeSize = .large) -> CGFloat {
        let row = WorkspaceRow(workspace: model.workspace, status: model.status, macName: model.macName,
                               offlineMacName: model.offlineMacName, compact: model.compact, glows: model.glows)
        let host = UIHostingController(rootView: row.dynamicTypeSize(type))
        return host.sizeThatFits(in: CGSize(width: 402, height: 1000)).height
    }

    /// Groups of rows that share a shape: within each, one height; across one-line and two-line, two.
    @Test(arguments: [DynamicTypeSize.large, .xxxLarge])
    func rowsOfOneShapeDrawAtOneHeight(type: DynamicTypeSize) throws {
        let long = String(repeating: "a long workspace name ", count: 8)
        let groups: [[WorkspaceRowModel]] = [
            // Two lines, no icon.
            [model("api", branch: "main"), model(long, branch: String(repeating: "feature/x-", count: 12)),
             model("docs", directory: "~/notes"), model("ops", macName: "Mac Studio"),
             model("w", status: .needsYou), model("x", status: .working, glows: true), model("y", status: .done),
             // Titles outside Latin text: emoji, CJK, Arabic (taller glyphs on the same line).
             model("🚀🔥 deploy", branch: "main"), model("日本語のワークスペース", branch: "main"),
             model("مساحة العمل", branch: "main")],
            // One line, no icon: idle with nothing to say, or compact.
            [model("scratch"), model(long), model("api", branch: "main", compact: true),
             model("z", status: .working, compact: true), model("off", status: .offline)],
            // Two lines with a symbol icon, and with an emoji; an icon that is neither draws none.
            [model("sym", branch: "main", icon: "terminal"), model(long, directory: "~/p", icon: "terminal")],
            [model("ham", branch: "main", icon: "hammer"), model(long, icon: "hammer", status: .working)],
            [model("plain", branch: "main", icon: "ab"), model("api2", branch: "main")],
            [model("emo", branch: "main", icon: "🚀"), model(long, icon: "🧪", status: .needsYou)],
        ]
        var heights: [AnyHashable: CGFloat] = [:]
        for group in groups {
            let first = try #require(group.first)
            let key = try #require(shape(first), "\(first.workspace.title) has no shape")
            let expected = height(first, type)
            for row in group {
                let rowShape = shape(row)
                let same = "\(row.workspace.title.prefix(12)) shape \(String(describing: rowShape)), group \(key)"
                #expect(rowShape == key, "\(same)")
                let drawn = height(row, type)
                let message = "\(same): \(drawn) pt, the shape's first row \(expected) pt at \(type)"
                #expect(abs(drawn - expected) <= 0.5, "\(message)")
            }
            if let other = heights[key] { #expect(abs(other - expected) <= 0.5) }
            heights[key] = expected
        }
        // Each symbol its own shape (they draw at their own heights).
        #expect(shape(model("a", branch: "main", icon: "terminal")) != shape(model("b", branch: "main", icon: "hammer")))
        let oneLine = try #require(shape(model("scratch")))
        let twoLines = try #require(shape(model("api", branch: "main")))
        #expect(oneLine != twoLines)
        let short = try #require(heights[oneLine])
        let tall = try #require(heights[twoLines])
        #expect(tall > short + 4, "a two-line row is \(tall) pt, a one-line row \(short) pt")
    }

    /// No shape where a row's lines may wrap (accessibility sizes) or for an item that is not a row.
    @Test func accessibilitySizesAndOtherItemsHaveNoShape() {
        #expect(shape(model("api", branch: "main"), .accessibilityMedium) == nil)
        let title = WorkspacesListEntry(id: "title.recent", section: "recent", kind: .title("Recent"))
        #expect(title.heightShape(.large) == nil)
        let fold = WorkspacesListEntry(id: "fold.mac-1", section: "fold.mac-1", kind: .fold(macID: "mac-1", version: 1))
        #expect(fold.heightShape(.large) == nil)
    }
}
#endif
