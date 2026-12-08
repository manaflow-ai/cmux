import CmuxNextCompat
import Foundation

/// Bounded lock-free Vyukov MPSC ring buffer for zero-lock main-thread action recording.
///
/// Producers call ``push(_:)`` with hardware atomic CAS + acquire/release ordering
/// (no locks, no syscalls, no heap contention). A single background consumer drains
/// published items via ``drain(into:)``. If the ring is full, ``push(_:)`` drops the
/// item and increments ``droppedCount`` rather than blocking.
public final class LockFreeActionRing<Element: Sendable>: @unchecked Sendable { // crash-allow: Vyukov bounded MPSC ring with atomic slot sequence guards
    public static var defaultCapacity: Int { 4096 }

    private let capacity: UInt64
    private let mask: UInt64
    private let sequences: UnsafeMutablePointer<Atomic<UInt64>>
    private let storage: UnsafeMutablePointer<Element?>
    private let tail = Atomic<UInt64>(0)
    private let head = Atomic<UInt64>(0)
    private let dropped = Atomic<UInt64>(0)

    /// Creates a ring buffer whose capacity is rounded up to a power of two (minimum 16).
    public init(capacity requestedCapacity: Int = 4096) {
        let clamped = max(16, requestedCapacity)
        var power: UInt64 = 16
        while power < UInt64(clamped) && power < (1 << 20) {
            power <<= 1
        }
        capacity = power
        mask = power - 1
        let count = Int(power)
        sequences = UnsafeMutablePointer<Atomic<UInt64>>.allocate(capacity: count)
        storage = UnsafeMutablePointer<Element?>.allocate(capacity: count)
        for index in 0..<count {
            sequences.advanced(by: index).initialize(to: Atomic<UInt64>(UInt64(index)))
            storage.advanced(by: index).initialize(to: nil)
        }
    }

    deinit {
        let count = Int(capacity)
        for index in 0..<count {
            storage.advanced(by: index).deinitialize(count: 1)
            sequences.advanced(by: index).deinitialize(count: 1)
        }
        storage.deallocate()
        sequences.deallocate()
    }

    /// Enqueues `element` without blocking. Returns `true` if accepted, `false` if full.
    @discardableResult
    public func push(_ element: Element) -> Bool {
        var pos = tail.load(ordering: .relaxed)
        // wakeup-allow: bounded lock-free CAS retry loop, exits on contention resolution or full ring
        while true {
            let slotIndex = Int(pos & mask)
            let seq = sequences.advanced(by: slotIndex).pointee.load(ordering: .acquiring)
            let diff = Int64(bitPattern: seq &- pos)
            if diff == 0 {
                let (exchanged, original) = tail.weakCompareExchange(
                    expected: pos,
                    desired: pos &+ 1,
                    ordering: .relaxed
                )
                if exchanged {
                    storage.advanced(by: slotIndex).pointee = element
                    sequences.advanced(by: slotIndex).pointee.store(pos &+ 1, ordering: .releasing)
                    return true
                }
                pos = original
            } else if diff < 0 {
                dropped.wrappingAdd(1, ordering: .relaxed)
                return false
            } else {
                pos = tail.load(ordering: .relaxed)
            }
        }
    }

    /// Drains all currently published items in FIFO order. Single consumer only.
    @discardableResult
    public func drain(into output: inout [Element]) -> Int {
        var count = 0
        var pos = head.load(ordering: .relaxed)
        // wakeup-allow: bounded drain of at most `capacity` ready ring slots
        while count < Int(capacity) {
            let slotIndex = Int(pos & mask)
            let seq = sequences.advanced(by: slotIndex).pointee.load(ordering: .acquiring)
            let diff = Int64(bitPattern: seq &- (pos &+ 1))
            if diff != 0 {
                break
            }
            if let element = storage.advanced(by: slotIndex).pointee {
                storage.advanced(by: slotIndex).pointee = nil
                output.append(element)
                count += 1
            }
            sequences.advanced(by: slotIndex).pointee.store(pos &+ capacity, ordering: .releasing)
            pos = pos &+ 1
        }
        if count > 0 {
            head.store(pos, ordering: .releasing)
        }
        return count
    }

    /// Whether at least one published slot is waiting to be drained.
    public var hasPending: Bool {
        let pos = head.load(ordering: .acquiring)
        let slotIndex = Int(pos & mask)
        let seq = sequences.advanced(by: slotIndex).pointee.load(ordering: .acquiring)
        return Int64(bitPattern: seq &- (pos &+ 1)) == 0
    }

    public var droppedCount: UInt64 {
        dropped.load(ordering: .relaxed)
    }
}
