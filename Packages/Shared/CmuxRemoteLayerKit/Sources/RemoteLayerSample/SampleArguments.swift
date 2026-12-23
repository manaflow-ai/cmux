import Foundation

/// The sample's command line, or the arguments of one surface cmux opens in its process (`surface.open`).
///
///   --cmux-sidebar            draw the sidebar sample (cmux adds it when the sample is the left sidebar's helper)
///   --cmux-window ID          the cmux window the surface draws the sidebar of
///   --sidebar-test-controls   show Crash, Hang and Quit under the sidebar sample's rows
///   --start-delay SECONDS     wait before connecting
///   --resize-markers          draw the resize markers over the pane sample
///   --draw-delay MS           take MS milliseconds more to lay out each new size
struct SampleArguments: Equatable {
    var sidebar = false
    var window: String?
    var sidebarTestControls = false
    var startDelay: Double?
    var resizeMarkers = false
    var drawDelay: Double = 0

    init(_ arguments: [String]) {
        /// The word after `name`, unless it is missing or another option.
        func value(_ name: String) -> String? {
            guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
            let word = arguments[index + 1]
            return word.hasPrefix("--") ? nil : word
        }
        /// A number of at least zero, else nil.
        func amount(_ name: String) -> Double? {
            value(name).flatMap(Double.init).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        }
        sidebar = arguments.contains("--cmux-sidebar")
        window = value("--cmux-window").flatMap { $0.isEmpty ? nil : $0 }
        sidebarTestControls = arguments.contains("--sidebar-test-controls")
        startDelay = amount("--start-delay").flatMap { $0 > 0 ? $0 : nil }
        resizeMarkers = arguments.contains("--resize-markers")
        drawDelay = amount("--draw-delay") ?? 0
    }
}

/// What the sample does on request, for the states cmux shows of a helper that crashed, hangs or quit. The pane
/// sample's buttons and the sidebar sample's test controls both end here.
struct SampleMisbehavior {
    /// A real crash, as a buggy helper would have: cmux must show the error state and keep running.
    func crash() {
        raise(SIGSEGV)
    }

    /// Never returns: cmux sees its input go unacknowledged and shows the not-responding state.
    func hang() -> Never {
        while true { sleep(1) }
    }

    /// A clean quit: cmux says the helper quit, not that it crashed.
    func quit() -> Never {
        exit(0)
    }
}
