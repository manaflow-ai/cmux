import Foundation

/// Reads of many hosts' permission lists at once (Screen Sharing over a fleet of hosts).
extension DeviceHub {
    /// The permission lists of `hosts`, read `width` at a time and written in one change: a write per host
    /// redrew every view that reads ``permissions`` once per host (a fleet of 150 hosts beachballed Screen
    /// Sharing, Leo 2026-11-29). A host whose read fails keeps the list it had; the last failure is reported.
    public func refreshPermissions(hosts: [String], width: Int = 6) async {
        let run = generation
        let client = self.client
        var read: [String: [HubPermission]] = [:]
        var failure: (any Error)?
        // concurrency-allow: bounded fan-out of URLSession reads; cancelling the caller cancels every child.
        await withTaskGroup(of: (String, Result<[HubPermission], any Error>).self) { group in
            var next = hosts.makeIterator()
            func add() -> Bool {
                guard let host = next.next() else { return false }
                group.addTask {
                    // One local, returned once (swiftlang/swift#92698 drops a tuple's first element at -O).
                    let result: Result<[HubPermission], any Error>
                    do { result = .success(try await client.permissions(host: host)) } catch { result = .failure(error) }
                    return (host, result)
                }
                return true
            }
            for _ in 0..<max(1, width) where !add() { break }
            while let (host, result) = await group.next() {
                switch result {
                case let .success(list): read[host] = list
                case let .failure(error): failure = error
                }
                if Task.isCancelled { group.cancelAll(); continue }
                _ = add()
            }
        }
        guard run == generation, !Task.isCancelled else { return }
        if !read.isEmpty { permissions.merge(read) { _, new in new } }
        if let failure { fail(failure) }
    }
}
