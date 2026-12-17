import CmuxSentryReporting
import Foundation
import os

/// A stand-in for the SDK that records what the app asks of it: a test never starts Sentry.
final class RecordingSentryRuntime: MobileSentryRuntime {
    struct State: Sendable {
        var running = false
        var starts: [MobileSentryOptions] = []
        var startTags: [[String: String]] = []
        var stops = 0
        var breadcrumbs: [MobileBreadcrumb] = []
        var tags: [String: String] = [:]
        var clears = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var snapshot: State { state.withLock { $0 } }
    var isRunning: Bool { state.withLock { $0.running } }

    func start(_ options: MobileSentryOptions, tags: [String: String]) {
        state.withLock {
            $0.running = true
            $0.starts.append(options)
            $0.startTags.append(tags)
            $0.tags = tags
        }
    }

    func stop() {
        state.withLock {
            $0.running = false
            $0.stops += 1
        }
    }

    func addBreadcrumb(_ breadcrumb: MobileBreadcrumb) {
        state.withLock { if $0.running { $0.breadcrumbs.append(breadcrumb) } }
    }

    func setTag(_ value: String, for key: String) {
        state.withLock { $0.tags[key] = value }
    }

    func clearBreadcrumbs() {
        state.withLock {
            $0.clears += 1
            $0.breadcrumbs = []
        }
    }
}
