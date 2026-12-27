import AppKit
import CmuxNextBrowserImport
import Foundation
import os
import Testing
@testable import CmuxNextImportCards

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct InstalledImportBrowserFinderOffMainTests {
    @Test func finderLoadsIconsOffMainAndReusesCachedResultAcrossCallers() async {
        let locateCalls = OSAllocatedUnfairLock(initialState: 0)
        let safariApp = URL(fileURLWithPath: "/System/Applications/Safari.app")
        let finder = InstalledImportBrowserFinder(locate: {
            locateCalls.withLock { $0 += 1 }
            return [(browser: .safari, app: safariApp)]
        })

        let first: [InstalledImportBrowser] = await withCheckedContinuation { continuation in
            finder.find { continuation.resume(returning: $0) }
        }
        #expect(first.count == 1)
        #expect(first.first?.browser == .safari)
        #expect(first.first?.icon.size.width ?? 0 > 0)
        #expect(locateCalls.withLock { $0 } == 1)

        // Second call returns immediately from the cached browsers array without re-running locate.
        let second: [InstalledImportBrowser] = await withCheckedContinuation { continuation in
            finder.find { continuation.resume(returning: $0) }
        }
        #expect(second.count == 1)
        #expect(locateCalls.withLock { $0 } == 1)
    }
}
