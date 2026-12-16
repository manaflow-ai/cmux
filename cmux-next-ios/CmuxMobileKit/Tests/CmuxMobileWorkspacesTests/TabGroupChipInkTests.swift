#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A tab group chip's name stays readable on its color: white text on yellow was 1.5:1.
@Suite struct TabGroupChipInkTests {
    @Test func lightGroupColorsTakeBlackText() {
        for token in ["yellow", "green", "cyan", "orange", "#F5F5F5"] {
            #expect(TabGroupChip.ink(on: token, dark: false) == .black, "\(token)")
        }
    }

    @Test func darkGroupColorsKeepWhiteText() {
        for token in ["blue", "red", "purple", "#202020"] {
            #expect(TabGroupChip.ink(on: token, dark: false) == .white, "\(token)")
        }
    }

    @Test func whiteContrastMatchesWCAG() {
        #expect(abs(TabGroupChip.whiteContrast(on: .black) - 21) < 0.01)
        #expect(abs(TabGroupChip.whiteContrast(on: .white) - 1) < 0.01)
    }
}
#endif
