#if os(iOS)
import Foundation
import OSLog
import QuartzCore
import UIKit

/// Builds the process's first text view once, when the main thread first goes idle after the shell
/// is on screen, instead of inside the first open of a screen that has one.
///
/// The first `UITextView` of a process loads the system's writing support before its initializer
/// returns: about 95 ms on the main thread, once (stack samples of a first open of the Chief
/// conversation, 2026-12-10: 94 of the composer's 108 ms). The app starts on Workspaces, which has
/// no text view, so that time fell into the first tap on the Chief tab. Here it falls into an idle
/// moment after launch, in a turn of its own, and after a change of screen that is still moving
/// (`ScreenHandoff`).
///
/// Once per process: the first `schedule()` adds one run-loop observer that removes itself the first
/// time it fires; every later call returns at once. A screen with a text view opened before then
/// pays the load itself, as before.
@MainActor
public final class TextInputWarmup {
    public static let shared = TextInputWarmup()

    private static let log = Logger(subsystem: "dev.cmux.mobile", category: "timing")
    private let build: @MainActor () -> Void
    private var scheduled = false
    public private(set) var isWarm = false

    /// `build`: what loads the system's text input (tests count its calls).
    public init(build: @escaping @MainActor () -> Void = { _ = UITextView(frame: .zero) }) {
        self.build = build
    }

    /// Builds the text view the next time the main run loop is about to wait (nothing else queued),
    /// one turn later so other work waiting for the same idle moment has had its own, or, while a
    /// change of screen is moving, once it has finished (`ScreenHandoff.whenStill`).
    public func schedule() {
        guard !scheduled else { return }
        scheduled = true
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 0) { [self] observer, _ in
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .defaultMode)
            DispatchQueue.main.async {
                // main-proof: the main queue.
                MainActor.assumeIsolated {
                    ScreenHandoff.whenStill("text-input") { self.warm() }
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .defaultMode)
    }

    private func warm() {
        guard !isWarm else { return }
        isWarm = true
        let start = CACurrentMediaTime()
        build()
        Self.log.info("timing launch text_input_warm \(Int(((CACurrentMediaTime() - start) * 1000).rounded()), privacy: .public)ms")
    }
}
#endif
