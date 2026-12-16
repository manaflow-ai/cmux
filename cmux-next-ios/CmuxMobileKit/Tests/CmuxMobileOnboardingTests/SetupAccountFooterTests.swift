#if os(iOS)
import SwiftUI
import Testing
@testable import CmuxMobileOnboarding

/// Setup's "Signed in as … · Sign out" footer stacked nothing at accessibility sizes: one
/// middle-truncated line ran edge to edge ("Angem…low.dev · Abmelden" in German at AX3).
@Suite struct SetupAccountFooterTests {
    @Test func stacksOnlyAtAccessibilitySizes() {
        #expect(!SetupFlow.footerStacks(.large))
        #expect(!SetupFlow.footerStacks(.xxxLarge))
        #expect(SetupFlow.footerStacks(.accessibility1))
        #expect(SetupFlow.footerStacks(.accessibility5))
    }
}
#endif
