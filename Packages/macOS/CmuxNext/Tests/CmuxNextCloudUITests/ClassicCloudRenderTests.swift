import AppKit
@testable import CmuxNextCloudUI
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Every state of the Cloud v1 pane draws, in light and dark. `CMUX_OFFSCREEN_PROOF_DIR` keeps the
/// pictures.
@MainActor @Suite(.serialized, .closesItsWindows) struct ClassicCloudRenderTests {
    private static let size = CGSize(width: 340, height: 520)

    private func themed<R>(_ appearance: OffscreenAppearance, _ body: () throws -> R) rethrows -> R {
        let store = ThemeScope.app.store, saved = store.appTheme != nil ? store.input : nil
        store.setAppTheme(from: appearance == .light ? ThemeInput(background: ThemeRGB(hex: 0xF5F5F7), foreground: ThemeRGB(hex: 0x1D1D1F))
            : ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xE5E5E7)))
        defer { store.setAppTheme(from: saved) }
        return try body()
    }

    private func pane() -> ClassicCloudPaneView {
        ClassicCloudPaneView(controller: ClassicCloudController(inventory: CloudClassicAppWiring(), host: .init(
            window: { nil }, currentMachine: { nil }, show: { _ in }, createWorkspace: { _ in "" }, errorText: { "\($0)" }, nextCloudOpen: { false })))
    }

    private var states: [(String, ClassicCloudPaneView.Content)] {
        let team = ClassicCloudHeaderView.Team(name: "Acme")
        var box = ClassicCloudMachineRow.Machine(id: "a", name: "build box", state: .connected, workspaces: [
            .init(id: "w1", name: "api", tabs: [.init(id: "t1", name: "zsh"), .init(id: "t2", name: "Docs", isBrowser: true)], isOpen: true), .init(id: "w2", name: "web"),
        ])
        box.tabs = .init(open: .ports, ports: [3000, 5173], portsPhase: .read)
        var idle = box // no server running: the hint wraps
        idle.tabs = .init(open: .ports, ports: [], portsPhase: .read)
        let gpu = ClassicCloudMachineRow.Machine(id: "b", name: "gpu", state: .paused, workspaces: [])
        let offline = "The server did not answer in time."
        return [
            ("loading", .init(load: .loading, team: team)), ("empty", .init(team: team)), ("failed", .init(load: .failed(offline), team: team)),
            ("needs-plan", .init(isEntitled: false, team: team)), ("switching-team", .init(team: .init(name: "Acme", isSwitching: true))),
            ("machines", .init(machines: [box, gpu], creates: [.init(id: "c", name: "new box", failure: nil), .init(id: "d", name: "big box", failure: offline)], count: "2/10", team: team)),
            ("no-ports", .init(machines: [idle], count: "1/10", team: team)),
            ("out-of-date", .init(load: .failed(offline), machines: [box, gpu], count: "2/10", team: team)),
        ]
    }

    @Test func everyStateOfThePaneDraws() throws {
        let proof = OffscreenProofSession(suite: "ClassicCloudRenderTests.pane")
        for appearance in OffscreenAppearance.allCases {
            var seen: [Data: String] = [:]
            for (name, content) in states {
                try themed(appearance) {
                    let pane = pane()
                    let image = try OffscreenViewRenderHarness.withStage(view: pane, size: Self.size, appearance: appearance, backdrop: appearance.defaultBackdrop) { stage, _ in
                        pane.render(content) // in the window: the pane draws its controller's content on the way in
                        return try stage.capture(settlePasses: 2)
                    }
                    let twin = image.bitmap.representation(using: .png, properties: [:]).flatMap { seen.updateValue(name, forKey: $0) }
                    #expect(twin == nil, "\(name) \(appearance) draws what \(twin ?? "") does")
                    let ink = try OffscreenViewRenderHarness.inkRatio(in: image, against: appearance.defaultBackdrop)
                    #expect(ink.nonEmptyPixelCount > 500, "\(name) \(appearance)")
                    try proof.saveRender(image, label: name, filename: "pane-\(name)-\(appearance.rawValue).png", ink: ink)
                }
            }
        }
    }

    @Test func theDialogsAPersonRarelySeesDraw() throws {
        let proof = OffscreenProofSession(suite: "ClassicCloudRenderTests.dialogs")
        let specs = [("create-team", ClassicCloudController.teamQuestion), ("create-error", ClassicCloudController.createError("big box", "The team has no room for another machine.")),
                     ("rename-workspace", ClassicCloudController.nameQuestion("api", clears: false)), ("rename-terminal", ClassicCloudController.nameQuestion("zsh", clears: true))]
        for appearance in OffscreenAppearance.allCases {
            for (name, spec) in specs {
                try themed(appearance) {
                    let card = CmuxDialogView(dialog: .standalone(spec) { _ in })
                    let image = try OffscreenViewRenderHarness.render(card, size: CGSize(width: 460, height: 240), appearance: appearance, backdrop: appearance.defaultBackdrop, settlePasses: 2)
                    let ink = try OffscreenViewRenderHarness.inkRatio(in: image, against: appearance.defaultBackdrop)
                    #expect(ink.nonEmptyPixelCount > 500, "\(name) \(appearance)")
                    try proof.saveRender(image, label: name, filename: "dialog-\(name)-\(appearance.rawValue).png", ink: ink)
                }
            }
        }
    }
}
