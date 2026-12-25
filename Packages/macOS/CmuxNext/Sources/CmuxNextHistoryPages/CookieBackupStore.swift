public import Foundation

/// Metadata of one saved cookie backup shown on the History page.
public nonisolated struct CookieBackupSummary: Equatable, Sendable {
    public let restoreID: String
    public let createdAt: Date
    public let site: String?

    public init(restoreID: String, createdAt: Date, site: String?) {
        self.restoreID = restoreID
        self.createdAt = createdAt
        self.site = site
    }
}

/// Narrow closure seam over the browser automation driver's `CookieBackups` store.
public nonisolated struct CookieBackupStore: Sendable {
    public let list: @Sendable () -> [CookieBackupSummary]
    public let remove: @Sendable (String) -> Bool

    public init(list: @escaping @Sendable () -> [CookieBackupSummary], remove: @escaping @Sendable (String) -> Bool) {
        self.list = list
        self.remove = remove
    }
}
