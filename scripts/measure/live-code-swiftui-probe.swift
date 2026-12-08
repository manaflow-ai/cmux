// The app half of scripts/measure/live-code-swiftui-probe.sh. One redraw mode per process:
//   invalidate  every view needsDisplay/needsLayout and a display (CmuxNextLiveCode's redraw before)
//   tick        the live code tick moves (ObservableObject and @Observable)
//   env         the root passes the tick's generation down as an environment value
//   rootview    the hosting view's rootView is set again
//   id          the root takes a new identity (.id), as the iPhone app's redraw does
// Each view records its body's last label and its @State's value; the line says which views showed
// the swapped code and which kept their state.
import AppKit
import Combine
import Observation
import SwiftUI

/// Stands in for a function a live code patch repoints.
nonisolated(unsafe) var label: () -> String = { "old" }

@MainActor var seen: [String: (label: String, state: Int)] = [:]

@MainActor final class Ticker: ObservableObject {
    static let shared = Ticker()
    @Published var generation = 0
}

@MainActor @Observable final class Tick {
    static let shared = Tick()
    var generation = 0
}

/// A design-token-style helper that reads the @Observable tick: a body that calls it depends on it.
@MainActor enum Tokens {
    static var accent: Color { _ = Tick.shared.generation; return .blue }
}

/// The InjectionIII-style property: a view that has it runs its body again on each tick.
@MainActor struct LiveObserved: DynamicProperty {
    @ObservedObject private var ticker = Ticker.shared
}

struct GenKey: EnvironmentKey { static let defaultValue = 0 }
extension EnvironmentValues {
    var liveGeneration: Int {
        get { self[GenKey.self] }
        set { self[GenKey.self] = newValue }
    }
}

struct Plain: View {
    @State private var kept = Int.random(in: 1...1_000_000)
    var body: some View {
        let text = label()
        seen["plain"] = (text, kept)
        return Text(text)
    }
}

struct Observed: View {
    private var live = LiveObserved()
    @State private var kept = Int.random(in: 1...1_000_000)
    var body: some View {
        let text = label()
        seen["observed"] = (text, kept)
        return Text(text)
    }
}

struct TokenUser: View {
    @State private var kept = Int.random(in: 1...1_000_000)
    var body: some View {
        let text = label()
        seen["token"] = (text, kept)
        return Text(text).foregroundStyle(Tokens.accent)
    }
}

struct EnvReader: View {
    @Environment(\.liveGeneration) private var generation
    @State private var kept = Int.random(in: 1...1_000_000)
    var body: some View {
        let text = label()
        seen["envReader"] = (text, kept)
        return Text(text)
    }
}

/// A parent with no dependency around an observed child: does the child still run?
struct Nested: View {
    var body: some View { VStack { Observed2() } }
}

struct Observed2: View {
    private var live = LiveObserved()
    @State private var kept = Int.random(in: 1...1_000_000)
    var body: some View {
        let text = label()
        seen["nestedObserved"] = (text, kept)
        return Text(text)
    }
}

/// A plain view inside an observed parent: does the parent's rerun reach it?
struct ObservedParent: View {
    private var live = LiveObserved()
    var body: some View { VStack { PlainChild() } }
}

struct PlainChild: View {
    @State private var kept = Int.random(in: 1...1_000_000)
    var body: some View {
        let text = label()
        seen["plainUnderObserved"] = (text, kept)
        return Text(text)
    }
}

struct Children: View {
    var body: some View {
        VStack { Plain(); Observed(); TokenUser(); EnvReader(); Nested(); ObservedParent() }
    }
}

struct PlainRoot: View {
    var body: some View { Children() }
}

struct EnvRoot: View {
    @ObservedObject var ticker = Ticker.shared
    var body: some View { Children().environment(\.liveGeneration, ticker.generation) }
}

struct IdRoot: View {
    @ObservedObject var ticker = Ticker.shared
    var body: some View { Children().id(ticker.generation) }
}

@MainActor func spin(_ seconds: Double = 0.3) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

@MainActor func invalidate(_ view: NSView) {
    view.needsDisplay = true
    view.needsLayout = true
    for subview in view.subviews { invalidate(subview) }
}

@main
struct Probe {
    @MainActor static func main() {
        let mode = CommandLine.arguments.dropFirst().first ?? "invalidate"
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let root: AnyView
        switch mode {
        case "env": root = AnyView(EnvRoot())
        case "id": root = AnyView(IdRoot())
        default: root = AnyView(PlainRoot())
        }
        let hosting = NSHostingView(rootView: root)
        window.contentView = hosting
        window.orderFrontRegardless()
        spin()
        let before = seen
        label = { "new" }
        let start = Date()
        switch mode {
        case "invalidate":
            invalidate(hosting)
            window.displayIfNeeded()
        case "rootview":
            hosting.rootView = root
        default:
            Ticker.shared.generation += 1
            Tick.shared.generation += 1
        }
        spin()
        var result: [String: Any] = ["mode": mode, "ms": Int(Date().timeIntervalSince(start) * 1000)]
        for (name, now) in seen.sorted(by: { $0.key < $1.key }) {
            let old = before[name]
            result[name] = ["showsNew": now.label == "new", "stateKept": old?.state == now.state]
        }
        let data = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(data: data, encoding: .utf8)!)
        window.close()
    }
}
