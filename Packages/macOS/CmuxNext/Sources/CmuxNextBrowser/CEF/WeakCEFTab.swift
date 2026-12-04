/// A tab a host creates after the frame commits; weak, so a tab closed meanwhile goes.
struct WeakCEFTab {
    weak var tab: CEFTab?
    init(_ tab: CEFTab) { self.tab = tab }
}
