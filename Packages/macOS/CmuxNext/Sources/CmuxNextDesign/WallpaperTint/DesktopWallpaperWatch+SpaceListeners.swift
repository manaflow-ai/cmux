public import Foundation

extension DesktopWallpaperWatch {
    /// Registers `handler` to run when `NSWorkspace.activeSpaceDidChangeNotification` fires.
    @discardableResult
    public func addActiveSpaceChangeListener(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        activeSpaceListeners[token] = handler
        return token
    }

    public func removeActiveSpaceChangeListener(_ token: UUID) {
        activeSpaceListeners.removeValue(forKey: token)
    }

    func notifyActiveSpaceListeners() {
        for listener in activeSpaceListeners.values { listener() }
    }
}
