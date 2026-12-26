#if DEBUG && os(iOS)
/// One fixture per launch for each DEBUG demo root (`TabHistoryDemoRoot`, `BrowserEventsDemoRoot`, ...).
///
/// The app's scene builds its root again on every change its body read, and `State(initialValue:)`
/// evaluates its argument each time, so a root that made its fixture in `init` made a new one on every
/// pass. A fixture with a browser tab is a web view and its WebContent process: the tab history
/// gallery made about 17 a second, and what the fixture read while it was made fed the next pass, so
/// the simulator ran 1,500 WebContent processes in a minute until its process bound shut it down.
/// Kept here, the root's second and later builds get the first fixture and read nothing.
@MainActor
enum DemoFixtures {
    private static var made: [String: AnyObject] = [:]

    /// The fixture of type `Fixture` (and `key`, for a root with several kinds) made once this launch.
    static func once<Fixture: AnyObject>(_ key: String = "", _ make: () -> Fixture) -> Fixture {
        let id = "\(Fixture.self)/\(key)"
        if let fixture = made[id] as? Fixture { return fixture }
        let fixture = make()
        made[id] = fixture
        return fixture
    }
}
#endif
