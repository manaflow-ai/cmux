public import CmuxNextDesign
public import CmuxNextTestSupport
public import Testing
import CoreGraphics

/// `DesignSettings.shared` is one object for the whole test process, and suites run in parallel. A test that
/// changes it (density, chrome style, glass, contrast) used to leave the change for whichever suite ran next, so the
/// failing set moved from run to run. This trait runs each test of a suite holding the settings' slot alone, and when
/// the test is done it records an issue if the test left the settings changed, then puts them back.
public nonisolated struct DesignSettingsHeld: SuiteTrait, TestTrait, TestScoping {
    public init() {}

    public var isRecursive: Bool { true }

    public func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        test.isSuite || testCase != nil ? nil : self
    }

    @concurrent public func provideScope(for test: Test, testCase: Test.Case?,
                                         performing function: @concurrent @Sendable () async throws -> Void) async throws {
        try await SwitchSlot.designSettings.held(capture: { Snapshot.take() }, restore: { $0.restore() }) { before in
            do { try await function() } catch {
                throw error
            }
            let after = await MainActor.run { Snapshot.take() }
            if after.text != before.text {
                Issue.record("\(test.name) left DesignSettings.shared changed (restore it with defer): was \(before.text), now \(after.text)")
            }
        }
    }

    /// The settings a test changes, kept to put back. A test that loads a cmux.json or sets a density takes one
    /// first and restores it in its `defer`, so it leaves the settings as it found them, whatever ran before it.
    public struct Snapshot: Sendable {
        let densityTokens: DensityTokens
        let chromeStyle: ChromeStyle
        let sidebarSurface: SidebarSurface
        /// Put back, not judged: every suite that starts the app's services sets it to the app's default.
        let sidebarBorder: SidebarBorder
        let toolbarButtonStyle: ToolbarButtonStyle
        let titleAreaContrast: CGFloat
        let previousGlass: Bool
        let liquidGlass: Bool
        let themeSlots: [String: String]

        @MainActor public static func take() -> Snapshot {
            let d = DesignSettings.shared
            return Snapshot(densityTokens: d.densityTokens, chromeStyle: d.chromeStyle, sidebarSurface: d.sidebarSurface,
                            sidebarBorder: d.sidebarBorder,
                            toolbarButtonStyle: d.toolbarButtonStyle, titleAreaContrast: d.titleAreaContrast,
                            previousGlass: d.previousGlass, liquidGlass: d.liquidGlass, themeSlots: d.themeSlots)
        }

        @MainActor public func restore() {
            let d = DesignSettings.shared
            d.densityTokens = densityTokens
            d.chromeStyle = chromeStyle
            d.sidebarSurface = sidebarSurface
            d.sidebarBorder = sidebarBorder
            d.toolbarButtonStyle = toolbarButtonStyle
            d.titleAreaContrast = titleAreaContrast
            d.previousGlass = previousGlass
            d.liquidGlass = liquidGlass
            d.themeSlots = themeSlots
        }

        var text: String {
            "\(densityTokens.family) \(chromeStyle) \(sidebarSurface) \(toolbarButtonStyle) \(titleAreaContrast) glass:\(previousGlass)/\(liquidGlass) slots:\(themeSlots.count)"
        }
    }
}

extension Trait where Self == DesignSettingsHeld {
    /// The suite changes `DesignSettings.shared`: each test holds it alone, and one that leaves it changed fails.
    public nonisolated static var designSettingsHeld: Self { DesignSettingsHeld() }
}
