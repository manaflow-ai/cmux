@testable import CmuxNextDesign
import Foundation
import Testing

/// RFD 0216 adoption 11: one density input and one accessibility input from the host, as root
/// attributes (`data-cmux-density`, `data-cmux-a11y` on every page's `<html>`, via ``WebTheme``) and as
/// the native environment (``HostInputs/environment``). Behind `experiments.hostInputs`, off by default.
@MainActor @Suite(.serialized) struct HostInputsTests {
    private func payload(_ theme: WebTheme) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(theme.payloadJSON.utf8)) as? [String: Any])
    }

    /// Runs `body` with `experiments.hostInputs` set to `on`, then restores the experiments.
    private func with<T>(_ on: Bool, _ body: () throws -> T) rethrows -> T {
        let design = DesignSettings.shared
        let before = design.experiments
        defer { design.experiments = before }
        design.experiments[HostInputs.experiment] = on
        return try body()
    }

    @Test func offIsTheDefault() {
        #expect(DesignSettings().experiment(HostInputs.experiment) == false)
    }

    /// Off: pages get neither attribute and the environment holds ``HostInputs/off``.
    @Test func offSendsNothing() throws {
        try with(false) {
            #expect(try payload(WebTheme(.unresolved))["hostInputs"] == nil)
            #expect(HostInputs.current() == nil)
            #expect(HostInputs.environment == .off)
        }
    }

    /// On: the page payload carries the density and accessibility inputs the apply script sets as
    /// root attributes, and the native environment holds the same values.
    @Test func onReachesTheWebviewAndTheEnvironment() throws {
        try with(true) {
            let density = DesignSettings.shared.densityTokens.id
            let inputs = try #require(try payload(WebTheme(.unresolved))["hostInputs"] as? [String: String])
            #expect(inputs["density"] == density)
            #expect(inputs["a11y"] == HostInputs.Accessibility.system.attribute)
            #expect(HostInputs.environment.density == density)
            #expect(HostInputs.environment.accessibility == .system)
            #expect(HostInputs.current(accessibility: [.contrast, .reduceTransparency])?.accessibility.attribute == "contrast reduce-transparency")
        }
    }

    /// The apply script writes both payload keys to `<html>` and removes them when the payload has none.
    @Test func theApplyScriptSetsAndClearsBothRootAttributes() {
        let script = WebTheme.bootstrapScript
        for attribute in ["data-cmux-density", "data-cmux-a11y"] {
            #expect(script.contains("root.setAttribute('\(attribute)'"))
            #expect(script.contains("root.removeAttribute('\(attribute)')"))
        }
    }

    @Test func accessibilityAttributeNamesEachOptionOrNone() {
        typealias A = HostInputs.Accessibility
        #expect(A([]).attribute == "none")
        #expect(A.contrast.attribute == "contrast")
        #expect(A([.differentiateWithoutColor, .contrast, .reduceTransparency]).attribute == "contrast reduce-transparency differentiate-without-color")
    }

    /// Turning the switch on repaints every open page.
    @Test func turningItOnRepaintsOpenPages() {
        let off = with(false) { WebTheme.pushInputs }
        let on = with(true) { WebTheme.pushInputs }
        #expect(off != on)
    }
}
