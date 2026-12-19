#if DEBUG
/// How many times each menu's content was built, by name: a menu built again while it is open
/// re-lays out under the finger (`MenuSnapshot`). Tests count a menu's builds over publishes of
/// state the menu does not show (agents at work, page loads) and expect none.
@MainActor public struct MenuBuildProbe {
    public init() {}
    public private(set) static var builds: [String: Int] = [:]

    /// The menu `name`'s content was built once more. Call it in the menu's content builder
    /// (`let _ = MenuBuildProbe.built("name")`).
    public static func built(_ name: String) {
        builds[name, default: 0] += 1
    }

    public static func count(_ name: String) -> Int { builds[name, default: 0] }
}
#endif
