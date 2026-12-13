import CmuxNextCompat
import Darwin
import Dispatch
import Foundation
import Network

/// Resolves direct proxy destinations to numeric IP endpoints off the Swift cooperative pool
/// before `ProxyConnection` opens a TCP socket, so refused local/private addresses never receive
/// a TCP SYN (no port-scan oracle) and `CmuxEgress.allowNamed` is never polluted.
final class DirectAddressResolver: Sendable {
    private struct Gate: Sendable {
        var active = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let maxConcurrentLookups = 8
    private let gate = Mutex(Gate())
    private let queue = DispatchQueue(
        label: "com.cmuxterm.next.remote-localhost.dns",
        qos: .userInitiated,
        attributes: .concurrent
    )

    func resolve(host: String, port: UInt16) async -> [NWEndpoint.Host] {
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard !bare.isEmpty else { return [] }
        if let v4 = IPv4Address(bare) { return [.ipv4(v4)] }
        if let v6 = IPv6Address(bare) { return [.ipv6(v6)] }
        await acquire()
        defer { release() }
        let queue = queue
        return await withCheckedContinuation { continuation in
            queue.async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM
                var result: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(bare, String(port), &hints, &result) == 0, let head = result else {
                    continuation.resume(returning: [])
                    return
                }
                defer { freeaddrinfo(head) }
                var hosts: [NWEndpoint.Host] = []
                var cursor: UnsafeMutablePointer<addrinfo>? = head
                while let entry = cursor {
                    defer { cursor = entry.pointee.ai_next }
                    guard let sa = entry.pointee.ai_addr else { continue }
                    if entry.pointee.ai_family == AF_INET {
                        let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                        var addr = sin.sin_addr
                        let data = Data(bytes: &addr, count: MemoryLayout<in_addr>.size)
                        if let v4 = IPv4Address(data) {
                            let resolved = NWEndpoint.Host.ipv4(v4)
                            if !hosts.contains(resolved) { hosts.append(resolved) }
                        }
                    } else if entry.pointee.ai_family == AF_INET6 {
                        let sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                        var addr = sin6.sin6_addr
                        let data = Data(bytes: &addr, count: MemoryLayout<in6_addr>.size)
                        if let v6 = IPv6Address(data) {
                            let resolved = NWEndpoint.Host.ipv6(v6)
                            if !hosts.contains(resolved) { hosts.append(resolved) }
                        }
                    }
                }
                continuation.resume(returning: hosts)
            }
        }
    }

    private func acquire() async {
        let limit = maxConcurrentLookups
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let acquired = gate.withLock { state -> Bool in
                if state.active < limit {
                    state.active += 1
                    return true
                }
                state.waiters.append(continuation)
                return false
            }
            if acquired { continuation.resume() }
        }
    }

    private func release() {
        let next: CheckedContinuation<Void, Never>? = gate.withLock { state in
            if !state.waiters.isEmpty { return state.waiters.removeFirst() }
            state.active = max(0, state.active - 1)
            return nil
        }
        next?.resume()
    }
}
