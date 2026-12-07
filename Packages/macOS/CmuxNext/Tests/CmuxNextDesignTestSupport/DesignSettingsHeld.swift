public import CmuxNextDesign
public import CmuxNextTestSupport
public import Testing
import CoreGraphics

/// `DesignSettings.shared` is one object for the whole test process, and suites run in parallel. A test that
/// changes it (density, chrome style, glass, contrast) used to leave the change for whichever suite ran next, so the
/// failing set moved from run to run. This trait runs each test of a suite holding the settings' slot alone and puts
/// the settings back when the test is done, so a test may set them on purpose. A suite that writes the settings
/// without the trait fails `DesignSettingsHeldGuardTests`, which scans the test sources.
public nonisolated struct DesignSettingsHeld: SuiteTrait, TestTrait, TestScoping {
    public init() {}

    public var isRecursive: Bool { true }

    public func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        test.isSuite || testCase != nil ? nil : self
    }

    @concurrent public func provideScope(for test: Test, testCase: Test.Case?,
                                         performing function: @concurrent @Sendable () async throws -> Void) async throws {
        let before = await MainActor.run { Snapshot.take() }
        try await SwitchSlot.designSettings.held(restore: { before.restore() }) {
            try await function()
        }
    }

    /// The settings a test changes, kept to put back.
    struct Snapshot: Sendable {
        let densityTokens: DensityTokens
        let chromeStyle: ChromeStyle
        let sidebarSurface: SidebarSurface
        let toolbarButtonStyle: ToolbarButtonStyle
        let titleAreaContrast: CGFloat
        let previousGlass: Bool
        let liquidGlass: Bool
        let themeSlots: [String: String]

        @MainActor static func take() -> Snapshot {
            let d = DesignSettings.shared
            return Snapshot(densityTokens: d.densityTokens, chromeStyle: d.chromeStyle, sidebarSurface: d.sidebarSurface,
                            toolbarButtonStyle: d.toolbarButtonStyle, titleAreaContrast: d.titleAreaContrast,
                            previousGlass: d.previousGlass, liquidGlass: d.liquidGlass, themeSlots: d.themeSlots)
        }

        @MainActor func restore() {
            let d = DesignSettings.shared
            d.densityTokens = densityTokens
            d.chromeStyle = chromeStyle
            d.sidebarSurface = sidebarSurface
            d.toolbarButtonStyle = toolbarButtonStyle
            d.titleAreaContrast = titleAreaContrast
            d.previousGlass = previousGlass
            d.liquidGlass = liquidGlass
            d.themeSlots = themeSlots
        }

    }
}

extension Trait where Self == DesignSettingsHeld {
    /// The suite changes `DesignSettings.shared`: each test holds it alone and gets it restored.
    public nonisolated static var designSettingsHeld: Self { DesignSettingsHeld() }
}
