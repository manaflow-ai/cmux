extension ActionRegistry {
    /// Binds one object's color family, the one path behind its Color menu, the palette, the CLI and MCP:
    /// `<prefix>.setColor` (its `color` argument, one of `colors`), `<prefix>.color.<name>` for each of `colors`, and
    /// `<prefix>.clearColor` (nil). Screens and tabs share it, so their color actions refuse, target and apply alike.
    ///
    /// - Parameters:
    ///   - prefix: The object's action prefix (`screen`, `tab`).
    ///   - colors: The palette's names (`GroupColor.allCases`' raw values).
    ///   - invalid: The refusal when `setColor` has no color of the palette.
    ///   - target: The invocation's object; nil when there is none (the lookup said why).
    ///   - set: Sets the object's color (nil clears it) and returns the change; it gets the invocation too, so an action
    ///     on a selection (several screens) can act on each.
    public func bindColorFamily<Target>(_ prefix: String, colors: [String], invalid: @escaping @MainActor () -> String,
                                        target: @escaping @MainActor (ActionInvocation) -> Target?,
                                        set: @escaping @MainActor (Target, String?, ActionInvocation) -> ActionEffect) {
        bindEffect(ActionID(rawValue: "\(prefix).setColor"), effect: { invocation in
            guard let object = target(invocation) else { return .done }
            guard let color = invocation["color"]?.stringValue, colors.contains(color) else { return .refused(invalid()) }
            return set(object, color, invocation)
        })
        for color in colors {
            bindEffect(ActionID(rawValue: "\(prefix).color.\(color)"), effect: { invocation in
                target(invocation).map { set($0, color, invocation) } ?? .done
            })
        }
        bindEffect(ActionID(rawValue: "\(prefix).clearColor"), effect: { invocation in target(invocation).map { set($0, nil, invocation) } ?? .done })
    }
}
