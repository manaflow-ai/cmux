import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeFilterChipAndChatColumnFastPathTests {
    @Test func filterChipCachesIntrinsicSizeAndTintStateAndRestoresLayerDrift() throws {
        let m1 = HomeSidebarHeaderMetrics.standard
        let chip = HomeFilterChip(title: "Unread", metrics: m1)
        let firstTint = try #require(chip.appliedTintState)
        #expect(chip.layer?.backgroundColor == firstTint.backgroundColor)

        let size1 = chip.intrinsicContentSize
        #expect(chip.cachedIntrinsicSize == size1)
        #expect(chip.fittingSize == size1)

        // Repeat applyTint() preserves cached intrinsic size and tint state.
        chip.applyTint()
        #expect(chip.appliedTintState == firstTint)
        #expect(chip.cachedIntrinsicSize == size1)

        // External layer drift is restored on the next applyTint().
        chip.layer?.backgroundColor = nil
        chip.applyTint()
        #expect(chip.layer?.backgroundColor == firstTint.backgroundColor)

        // Metrics change invalidates cached intrinsic size and updates width/height.
        var m2 = m1
        m2.chipFontSize += 4
        m2.chipPadding += 6
        m2.chipHeight += 4
        chip.metrics = m2
        #expect(chip.cachedIntrinsicSize == nil)
        let size2 = chip.intrinsicContentSize
        #expect(chip.cachedIntrinsicSize == size2)
        #expect(size2.width > size1.width)
        #expect(size2.height == m2.chipHeight)

        chip.frame = NSRect(x: 0, y: 0, width: size2.width, height: size2.height)
        chip.layout()
        let expectedRadius = Metrics.buttonCornerRadius(fitting: chip.bounds.size)
        #expect(chip.layer?.cornerRadius == expectedRadius)
        chip.layout()
        #expect(chip.layer?.cornerRadius == expectedRadius)
    }

    @Test func chatColumnCachesButtonLayoutAcrossHorizontalResizeAndRestoresFrameDrift() throws {
        let column = HomeChatColumnView(
            content: NSView(),
            compose: HomeChatComposeButton(label: "Compose")
        )
        column.frame = NSRect(x: 0, y: 0, width: 420, height: 600)
        column.layout()

        let layout1 = try #require(column.cachedButtonLayout)
        #expect(layout1.height == 600)
        #expect(column.chats.frame == layout1.chatsFrame)
        #expect(column.compose.frame == layout1.composeFrame)

        // Horizontal-only resize keeps cached button layout unchanged.
        column.frame = NSRect(x: 0, y: 0, width: 540, height: 600)
        column.layout()
        #expect(column.cachedButtonLayout == layout1)
        #expect(column.chats.frame == layout1.chatsFrame)

        // External frame drift is repaired on the next layout pass.
        column.chats.frame = .zero
        column.layout()
        #expect(column.chats.frame == layout1.chatsFrame)

        // Vertical resize invalidates and moves both buttons.
        column.frame = NSRect(x: 0, y: 0, width: 540, height: 720)
        column.layout()
        let layout2 = try #require(column.cachedButtonLayout)
        #expect(layout2.height == 720)
        #expect(layout2.chatsFrame.origin.y != layout1.chatsFrame.origin.y)
        #expect(column.chats.frame == layout2.chatsFrame)
        #expect(column.compose.frame == layout2.composeFrame)

        // Visibility transitions stay exact.
        column.showsCompose = true
        #expect(!column.chats.isHidden)
        #expect(!column.compose.isHidden)
        column.showsTopLeftButtons = false
        #expect(column.chats.isHidden)
        #expect(column.compose.isHidden)
    }
}
