import Foundation
@testable import CmuxNextOnboarding
import Testing

@MainActor
@Suite struct ImmersiveWindowFrameLockTests {
    private let a = CGRect(x: 0, y: 0, width: 800, height: 600)
    private let b = CGRect(x: 10, y: 20, width: 800, height: 600)

    @Test func anOldCompletionCannotEndAnAnimationToTheSameFrame() {
        let window = NSObject()
        var lock = ImmersiveWindowFrameLock()
        lock.setTarget(a, window: ObjectIdentifier(window))
        let first = lock.begin()
        lock.setTarget(b, window: ObjectIdentifier(window))
        let second = lock.begin()
        lock.setTarget(a, window: ObjectIdentifier(window))
        let third = lock.begin()
        lock.finish(first)
        #expect(lock.isUpdating)
        lock.finish(second)
        #expect(lock.isUpdating)
        lock.finish(third)
        #expect(!lock.isUpdating)
        #expect(lock.target == a)
    }

    @Test func repeatedLayoutForTheSameWindowAndFrameKeepsTheCurrentUpdate() {
        let window = NSObject()
        var lock = ImmersiveWindowFrameLock()
        lock.setTarget(a, window: ObjectIdentifier(window))
        let update = lock.begin()
        lock.setTarget(a, window: ObjectIdentifier(window))
        #expect(lock.isUpdating)
        lock.finish(update)
        #expect(!lock.isUpdating)
    }

    @Test func changingTheTargetWithoutAnAnimationClearsTheOldUpdate() {
        let window = NSObject()
        var lock = ImmersiveWindowFrameLock()
        lock.setTarget(a, window: ObjectIdentifier(window))
        let old = lock.begin()
        lock.setTarget(b, window: ObjectIdentifier(window))
        #expect(!lock.isUpdating)
        #expect(lock.target == b)
        let next = lock.begin()
        lock.finish(old)
        #expect(lock.isUpdating)
        lock.finish(next)
        #expect(!lock.isUpdating)
    }

    @Test func aReplacementWindowWithTheSameFrameHasItsOwnUpdate() {
        let firstWindow = NSObject()
        let secondWindow = NSObject()
        var lock = ImmersiveWindowFrameLock()
        lock.setTarget(a, window: ObjectIdentifier(firstWindow))
        let old = lock.begin()
        lock.setTarget(a, window: ObjectIdentifier(secondWindow))
        #expect(!lock.isUpdating)
        let next = lock.begin()
        lock.finish(old)
        #expect(lock.isUpdating)
        lock.finish(next)
        #expect(!lock.isUpdating)
    }

    @Test func dismissAndPresentInvalidatesOldCompletions() {
        let window = NSObject()
        var lock = ImmersiveWindowFrameLock()
        lock.setTarget(a, window: ObjectIdentifier(window))
        let old = lock.begin()
        lock.reset()
        #expect(lock.target == nil)
        #expect(!lock.isUpdating)
        lock.setTarget(a, window: ObjectIdentifier(window))
        let next = lock.begin()
        lock.finish(old)
        #expect(lock.isUpdating)
        lock.finish(next)
        #expect(!lock.isUpdating)
    }

    @Test func repeatedCompletionsCannotClearAReplacementUpdate() {
        let window = NSObject()
        var lock = ImmersiveWindowFrameLock()
        lock.setTarget(a, window: ObjectIdentifier(window))
        let first = lock.begin()
        lock.finish(first)
        let next = lock.begin()
        lock.finish(first)
        #expect(lock.isUpdating)
        lock.finish(next)
        #expect(!lock.isUpdating)
    }
}
