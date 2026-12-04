/// What the shared list disk cache holds now (``ListDiskCache/usage()``): each quota's bytes and
/// entries against its cap, and the total against the total cap.
public struct ListDiskUsage: Sendable, Hashable {
    /// One quota's use.
    public struct Quota: Sendable, Hashable, Identifiable {
        public var quota: ListDiskQuota
        public var bytes: Int
        public var capBytes: Int
        public var entries: Int
        public var id: ListDiskQuota { quota }

        public init(quota: ListDiskQuota, bytes: Int, capBytes: Int, entries: Int) {
            self.quota = quota
            self.bytes = bytes
            self.capBytes = capBytes
            self.entries = entries
        }
    }

    /// Every quota, in ``ListDiskQuota/allCases`` order.
    public var quotas: [Quota]
    public var totalBytes: Int
    public var totalCapBytes: Int

    public init(quotas: [Quota], totalBytes: Int, totalCapBytes: Int) {
        self.quotas = quotas
        self.totalBytes = totalBytes
        self.totalCapBytes = totalCapBytes
    }

    /// The use of `quota`.
    public subscript(quota: ListDiskQuota) -> Quota {
        quotas.first { $0.quota == quota } ?? Quota(quota: quota, bytes: 0, capBytes: quota.capBytes, entries: 0)
    }
}
