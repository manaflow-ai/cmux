import CmuxNextCloud
import Foundation
import Observation

/// What the New Machine dialog asks Classic for: a new machine, or a fork of `source` (which keeps the source's size, network
/// and agents).
nonisolated struct ClassicCloudCreateRequest: Equatable, Sendable {
    nonisolated struct Source: Equatable, Sendable { var id, name: String }

    var name: String?
    /// Nil: the plan's own default size.
    var memoryMb: Int?
    var network: ClassicCloudNetworkPolicy?
    var keepsAgentsUpdated = false
    var source: Source?

    /// The pending row's name.
    var title: String { name ?? source.map { ClassicCloudStrings.forkOf($0.name) } ?? ClassicCloudStrings.newMachine }
}

/// One machine on its way: the pane lists it until Classic answers, and a failed one until it is retried or dismissed.
@MainActor
@Observable
final class ClassicCloudCreate {
    let id = UUID().uuidString
    let request: ClassicCloudCreateRequest
    /// Classic's reason, once it failed.
    fileprivate(set) var failure: String?
    /// Names this press to Classic, so asking again after a lost answer never makes a second machine.
    @ObservationIgnored fileprivate var key = UUID().uuidString
    @ObservationIgnored fileprivate var isCancelled = false

    init(_ request: ClassicCloudCreateRequest) { self.request = request }

    /// Whether Classic may still make (or have made) the machine after `error`: its answer was lost, or it says the first
    /// request still runs. Only a definite no lets the next try be a new request.
    nonisolated static func mayHaveMade(after error: any Error) -> Bool {
        switch error {
        case CloudAPIError.timedOut, CloudAPIError.transport, CloudAPIError.decoding: true
        case CloudAPIError.http(let status, let code, _, _, _): code.map { ["vm_create_in_progress", "vm_operation_in_progress"].contains($0) } ?? (status >= 500)
        default: false
        }
    }

    /// Asks Classic for the machine. The key stays while an earlier try may have made one, so Retry finds that one.
    func make(with vms: CloudClassicVMs) async throws -> CloudClassicVMs.VM {
        do { return try await vms.make(request, key: key) } catch {
            if !Self.mayHaveMade(after: error) { key = UUID().uuidString }
            throw error
        }
    }

    /// Deletes the machine of a cancelled create whose answer was lost, found again by its key. False: it may still be there.
    func undo(with vms: CloudClassicVMs, after error: any Error, while isCurrent: () -> Bool) async -> Bool {
        guard Self.mayHaveMade(after: error) else { return true }
        for _ in 0..<2 where isCurrent() {
            do {
                let vm = try await vms.make(request, key: key)
                guard isCurrent() else { return false }
                do { try await vms.delete(vm.id) } catch { return false }
                return true
            } catch {
                if !Self.mayHaveMade(after: error) { return true }
            }
        }
        return false
    }
}

extension CloudClassicAppWiring {
    /// Lists `request` as on its way; ``finish(_:errorText:)`` makes it.
    func begin(_ request: ClassicCloudCreateRequest) -> ClassicCloudCreate {
        let create = ClassicCloudCreate(request)
        creates.append(create)
        return create
    }

    /// Makes the machine, which then takes its pending row's place. A cancelled one is deleted as soon as Classic has made
    /// it; a failed one stays listed with its reason.
    func finish(_ create: ClassicCloudCreate, errorText: (any Error) -> String) async throws -> CloudClassicVMs.VM {
        guard let vms, let scope = account else { throw ClassicCloudController.gone }
        create.failure = nil
        do {
            let vm = try await create.make(with: vms)
            if create.isCancelled {
                do { try await vms.delete(vm.id) } catch { reload() } // still there: the list shows it
                throw CancellationError()
            }
            drop(create)
            // The account may have changed while Classic made it: it is that account's machine, not this list's.
            guard account == scope, adopt(vm) != nil else { throw CancellationError() }
            reload()
            return vm
        } catch {
            if error is CancellationError { throw error }
            if create.isCancelled {
                // Cancelled, but it may exist and cost money: when it cannot be found and deleted, its row comes back.
                if !(await create.undo(with: vms, after: error, while: { account == scope })), account == scope {
                    create.isCancelled = false
                    create.failure = errorText(error)
                    creates.append(create)
                    reload()
                }
                throw CancellationError()
            }
            create.failure = errorText(error)
            throw error
        }
    }

    func cancel(_ create: ClassicCloudCreate) {
        create.isCancelled = true
        drop(create)
    }

    func drop(_ create: ClassicCloudCreate) { creates.removeAll { $0 === create } }
}

/// The person's own order of their machines: pinned ones first, then as moved, then as Classic lists them. Kept on this Mac.
nonisolated struct ClassicCloudMachineOrder: Codable, Equatable, Sendable {
    var pinned: Set<String> = []
    var ids: [String] = []

    private static func key(_ account: String) -> String { "cloud.classic.machineOrder.\(account)" }

    static func read(account: String) -> Self {
        UserDefaults.standard.data(forKey: key(account)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init()
    }

    func save(account: String) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.key(account))
    }

    func sorted(_ listed: [String]) -> [String] {
        let places = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return listed.enumerated().sorted { a, b in
            let (left, right) = (pinned.contains(a.element), pinned.contains(b.element))
            if left != right { return left }
            let (from, to) = (places[a.element] ?? .max, places[b.element] ?? .max)
            return from == to ? a.offset < b.offset : from < to
        }.map(\.element)
    }

    /// Where `id` may move in `shown` by `step`: among its own kind, pinned or not.
    func canMove(_ id: String, by step: Int, in shown: [String]) -> Bool {
        guard let index = shown.firstIndex(of: id), shown.indices.contains(index + step) else { return false }
        return pinned.contains(id) == pinned.contains(shown[index + step])
    }

    /// Puts `id` in the gap before `index` of `shown`, as near as its own kind allows: pinned machines stay first.
    mutating func place(_ id: String, before index: Int, in shown: [String]) {
        guard let from = shown.firstIndex(of: id) else { return }
        var next = shown
        next.remove(at: from)
        let pins = next.count(where: pinned.contains), to = index > from ? index - 1 : index
        next.insert(id, at: pinned.contains(id) ? min(max(0, to), pins) : min(max(pins, to), next.count))
        ids = next
    }

    mutating func move(_ id: String, by step: Int, in shown: [String]) {
        guard canMove(id, by: step, in: shown), let index = shown.firstIndex(of: id) else { return }
        ids = shown
        ids.swapAt(index, index + step)
    }
}
