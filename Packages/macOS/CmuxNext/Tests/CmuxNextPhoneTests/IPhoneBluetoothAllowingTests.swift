import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextPhone
import CmuxNextPhoneActions
import CmuxNextSettings

/// Allow Bluetooth's few seconds (owner 2026-12-15: the checkmark came three silent seconds after the click): the line
/// says cmux is checking and shows progress instead of the button at once, and the read the click asks for is never
/// lost behind a read already running.
@MainActor
@Suite struct IPhoneBluetoothAllowingTests {
    static func status(_ next: IPhoneBluetoothStatus.Next?) -> IPhoneBluetoothStatus {
        IPhoneBluetoothStatus(phone: nil, phoneName: "iPhone", next: next, macName: "Mac")
    }

    @Test func allowingSaysSoWithProgressAndNoButton() {
        let allowing = Self.status(.allowBluetooth).allowing
        #expect(allowing.next == .allowingBluetooth)
        #expect(allowing.isBusy)
        #expect(!allowing.offersAllowBluetooth)
        #expect(!allowing.line.isEmpty)
        #expect(allowing.line != Self.status(.allowBluetooth).line)
    }

    @Test func settingsReadsBusyWhileAllowing() {
        guard case .object(let allowing) = IPhoneUsePage.statusJSON(Self.status(.allowBluetooth).allowing),
              case .object(let asked) = IPhoneUsePage.statusJSON(Self.status(.allowBluetooth)) else {
            Issue.record("the status is not an object")
            return
        }
        #expect(allowing["busy"] == .bool(true))
        #expect(allowing["allow_bluetooth"] == .bool(false))
        #expect(asked["busy"] == .bool(false))
        #expect(asked["allow_bluetooth"] == .bool(true))
    }

    @Test func allowingKeepsAllowBluetoothTheCurrentStep() {
        let states = Dictionary(uniqueKeysWithValues: Self.status(.allowBluetooth).allowing.steps.map { ($0.step, $0.state) })
        #expect(states[.trust] == .done)
        #expect(states[.macBluetooth] == .done)
        #expect(states[.allowBluetooth] == .current)
        #expect(states[.pair] == .todo)
    }

    @Test(arguments: [IPhoneBluetoothStatus.Next?.none, .pair, .trust, .macBluetoothOff, .checking])
    func onlyTheAllowStepTurnsIntoAllowing(next: IPhoneBluetoothStatus.Next?) {
        let status = Self.status(next)
        #expect(status.allowing == status)
        #expect(!status.isBusy)
    }

    @Test(.timeLimit(.minutes(1)))
    func aForcedReadWhileAnotherRunsStillRuns() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bt-allowing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = ListGate()
        let service = PhoneService(backend: GatedPhones(gate: gate), recordings: folder.appending(path: "recordings"),
                                   scratch: folder.appending(path: "scratch"))
        service.statusReader = IPhoneBluetoothStatusReader(work: BackgroundWork(label: "test.bt-allowing"), macName: { "Mac" })
        var lists = gate.lists.makeAsyncIterator()

        service.refreshBluetoothStatus(force: true)
        #expect(await lists.next() == 1)
        // The click's read, while the first one is still listing phones.
        service.readAllowedBluetooth()
        await gate.open()
        #expect(await lists.next() == 2)
    }
}

/// Counts phone lists and holds the first one until opened.
private actor ListGate {
    nonisolated let lists: AsyncStream<Int>
    private nonisolated let listed: AsyncStream<Int>.Continuation
    private var count = 0
    private var opened = false
    private var waiter: CheckedContinuation<Void, Never>?

    init() { (lists, listed) = AsyncStream<Int>.makeStream() }

    func enter() async {
        count += 1
        listed.yield(count)
        guard count == 1, !opened else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        opened = true
        waiter?.resume()
        waiter = nil
    }
}

private struct GatedPhones: PhoneBackend {
    struct Absent: Error {}
    let gate: ListGate
    func devices() async throws -> [PhoneDevice] {
        await gate.enter()
        return []
    }
    func capabilities(for device: PhoneDevice) -> PhoneCapabilities { [] }
    func boot(_ id: PhoneDeviceID) async throws { throw Absent() }
    func shutdown(_ id: PhoneDeviceID) async throws { throw Absent() }
    func screenshot(_ id: PhoneDeviceID, to file: URL) async throws { throw Absent() }
    func startVideo(_ id: PhoneDeviceID, to file: URL) async throws -> any PhoneRunningCommand { throw Absent() }
    func startLog(_ id: PhoneDeviceID, to file: URL) async throws -> (any PhoneRunningCommand)? { nil }
    func send(_ input: PhoneInput, to id: PhoneDeviceID) async throws { throw Absent() }
}
