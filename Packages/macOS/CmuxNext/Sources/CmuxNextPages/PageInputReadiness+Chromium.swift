extension PageInputReadiness {
    /// Makes `edit` in the focused editable element of a Chromium page (the page view's `editor`).
    static func applyInChromium(_ edit: PageInputReadiness.Edit, token: String?, expectedEpoch: Int?, in page: any PageChromiumPage) async -> Bool {
        let expression = "(function () {\n\(PageInputReadiness.editScript(edit, token: token, expectedEpoch: expectedEpoch))\n})()"
        guard let json = try? await page.devTools("Runtime.evaluate", params: ["expression": expression, "returnByValue": true]) else {
            return false
        }
        return ChromiumPageHostWire.evaluationIsTrue(json)
    }

    /// The readiness script's state now (``refresh()``), as an evaluation's value: no binding call.
    static func chromiumState(in page: any PageChromiumPage) async -> String? {
        let params: [String: any Sendable] = ["expression": PageInputReadiness.stateExpression, "returnByValue": true]
        guard let json = try? await page.devTools("Runtime.evaluate", params: params) else { return nil }
        return ChromiumPageHostWire.evaluationString(json)
    }
}
