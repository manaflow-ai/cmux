#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// VoiceOver on a closed disclosure drawn natively (a thought, tool row or group at rest): what it
/// reads is the cell's accessibility tree, so the line must be one button that says it is
/// collapsed and what a double tap does, as the open SwiftUI line says "Expanded" (cmux#45282's
/// accessibility fix, kept when its Worked for fold was undone).
@MainActor
@Suite struct NativeDisclosureAccessibilityTests {
    @Test func aClosedThoughtReadsAsOneCollapsedButtonOnTheContentView() throws {
        let environment = ChatNativeEnvironment(width: 362, category: .large, wrapCode: false)
        let layout = try #require(ChatNativeLayout.make(.thought(text: "The 404 path retries.\nInspect the backoff.", isLive: false), id: "th-1",
                                                        expanded: false, environment: environment),
                                  "a closed thought is drawn natively")
        let cell = ChatNativeRowCell(frame: CGRect(x: 0, y: 0, width: 402, height: layout.height))
        cell.apply(layout, actions: ChatNativeActions())
        cell.layoutIfNeeded()

        let elements = (cell.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        #expect(elements.count == 1, "the line is one element, not its words and chevron apart: \(elements)")
        let line = try #require(elements.first as? UIAccessibilityElement)
        #expect(line.accessibilityTraits.contains(.button))
        #expect(line.accessibilityLabel == "The 404 path retries.")
        #expect(line.accessibilityValue == "Collapsed")
        #expect(line.accessibilityHint == "Shows details")

        // The app's accessibility tree walks the cell's content view, not the cell's own list: on
        // the fleet simulator (step 6e3909152bd42115b3975c3c) a closed line read as bare text and an
        // Image "Forward", no button. The content view carries the tree.
        let content = (cell.contentView.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        #expect(content.count == 1, "the content view exposes the line as one element: \(content)")
        let reached = try #require(content.first as? UIAccessibilityElement)
        #expect(reached === line, "the same element the cell lists")
        #expect(reached.accessibilityContainer === cell.contentView, "its frame is in the content view's space")
    }
}
#endif
