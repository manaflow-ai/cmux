import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxNextPages
@testable import CmuxNextSettings
@testable import CmuxNextOnboarding
import CmuxNextTestSupport
import Foundation
import Testing

extension OnboardingMakeItYoursStepTests {
    @Test func setupTitlebarDragsTheHostFromEitherOverlayBackend() throws {
        final class DragWindow: NSWindow {
            var presses: [NSEvent] = []
            override func performDrag(with event: NSEvent) { presses.append(event) }
        }
        _ = NSApplication.shared
        let frame = NSRect(x: 100, y: 100, width: 900, height: 700)
        let host = DragWindow(contentRect: frame, styleMask: [.titled, .fullSizeContentView],
                              backing: .buffered, defer: false)
        let panel = NSPanel(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        panel.isReleasedWhenClosed = false
        defer { panel.close(); host.close() }

        for surface in [host, panel] as [NSWindow] {
            let root = try #require(surface.contentView)
            let container = SetupModalContainer(frame: root.bounds)
            container.hostWindow = host
            root.addSubview(container)
            defer { container.removeFromSuperview() }
            func press(_ fromTop: CGFloat, flags: NSEvent.ModifierFlags = []) throws {
                let point = container.convert(NSPoint(x: 510, y: container.bounds.maxY - fromTop), to: nil)
                let event = try #require(NSEvent.mouseEvent(
                    with: .leftMouseDown, location: point, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: surface.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                container.mouseDown(with: event)
            }
            try press(19, flags: .control)
            try press(39)
            #expect(host.presses.isEmpty)
            try press(19)
            #expect(host.presses.count == 1)
            // The press names the host. AppKit looks that window up by its number, which it has only with a window server.
            #expect(host.presses.first?.windowNumber == host.windowNumber)
            if host.windowNumber > 0 { #expect(host.presses.first?.window === host) }
            #expect(host.presses.first?.locationInWindow == NSPoint(x: 510, y: host.frame.height - 19))
            host.presses.removeAll()
        }
    }

    @Test func setupSendsOnlyAppearanceWhenTheRestOfThePageHasNotChanged() async throws {
        _ = NSApplication.shared
        let model = OnboardingModel(services: MockOnboardingServices(), step: .makeItYours, choices: Source())
        model.makeItYours.start()
        defer { model.makeItYours.stop() }
        await Self.until { model.makeItYours.loaded }
        let state = SetupModalState(model: model)
        state.selectStep(.makeItYours)
        let provider = SetupModalPageProvider(state: state)
        let stream = "cmux.onboarding.changed"
        var events: [JSONValue] = []
        var legacy: [JSONValue] = []
        let compact = try await provider.subscribe(stream, filter: ["setupAppearance": true], context: clicked(1)) { events.append($0) }
        defer { compact.cancel() }
        let full = try await provider.subscribe(stream, filter: [:], context: clicked(2)) { legacy.append($0) }
        defer { full.cancel() }
        // The grant icons finish asynchronously and correctly trigger full events.
        await Self.until {
            guard let computerUse = events.last?["computerUse"], let rows = computerUse["rows"]?.arrayValue else { return false }
            return computerUse["helperIcon"]?["src"] != nil && rows.allSatisfy { $0["icon"]?["src"] != nil }
        }
        #expect(events.first?["makeItYours"]?["backgrounds"] != nil)

        _ = try await provider.call("cmux.onboarding.makeItYours.textSize", params: ["value": 16], context: clicked(3))
        await Self.until { events.last?["setupAppearance"]?["textSize"] == 16 && legacy.last?["textSize"] == 16 }
        #expect(events.last?["setupAppearance"]?["textSize"] == 16)
        #expect(legacy.last?["textSize"] == 16)
        #expect(events.last?["makeItYours"] == nil)
        #expect(legacy.last?["makeItYours"]?["backgrounds"] != nil)

        _ = try await provider.call("cmux.onboarding.makeItYours.density", params: ["value": "comfortable"], context: clicked(4))
        _ = try await provider.call("cmux.onboarding.makeItYours.chromeStyle", params: ["value": "shell"], context: clicked(5))
        _ = try await provider.call("cmux.onboarding.makeItYours.textSize", params: ["value": .null], context: clicked(6))
        let expected: JSONValue = ["setupAppearance": ["chromeStyle": "shell", "density": "comfortable", "textSize": .null]]
        await Self.until { events.last == expected }
        #expect(events.last == expected)

        // The host can coalesce clicks back to the same value. The operation
        // ID must still advance so the client can retire both pending edits.
        for (event, style) in [(7, "flat"), (8, "shell")] {
            let context = PageCallContext(page: "cmux.onboarding", opid: "pick-\(event)", userGesture: true, gestureEvent: Double(event))
            _ = try await provider.call("cmux.onboarding.makeItYours.chromeStyle", params: ["value": .string(style)], context: context)
        }
        await Self.until { events.last?["setupAppearance"]?["appearanceOpID"] == "pick-8" }
        #expect(events.last?["setupAppearance"]?["appearanceOpID"] == "pick-8")
        var backdropEvents: [JSONValue] = []
        let backdrop = try await provider.subscribe(stream, filter: ["setupAppearance": true, "setupBackdrop": true],
                                                    context: clicked(9)) { backdropEvents.append($0) }
        defer { backdrop.cancel() }
        await Self.until { backdropEvents.last?["makeItYours"] != nil }
        let blur = PageCallContext(page: "cmux.onboarding", opid: "blur", userGesture: true, gestureEvent: 10)
        _ = try await provider.call("cmux.onboarding.makeItYours.material", params: ["value": "glass-clear"], context: blur)
        await Self.until { backdropEvents.last?["setupAppearance"]?["appearanceOpID"] == "blur" }
        #expect(backdropEvents.last?["setupAppearance"]?["material"] == "glass-clear")
        let picture = PageCallContext(page: "cmux.onboarding", opid: "picture", userGesture: true, gestureEvent: 11)
        _ = try await provider.call("cmux.onboarding.makeItYours.background", params: ["id": "hokusai-great-wave"], context: picture)
        await Self.until {
            backdropEvents.last?["setupAppearance"]?["appearanceOpID"] == "picture" &&
                events.last?["makeItYours"]?["background"] == "hokusai-great-wave"
        }
        #expect(backdropEvents.last?["setupAppearance"]?["background"] == "hokusai-great-wave")
        #expect(backdropEvents.last?["setupAppearance"]?["material"] == "glass-clear")
        #expect(backdropEvents.last?["makeItYours"] == nil)
        #expect(events.last?["makeItYours"]?["material"] == "glass-clear")
        model.makeItYours.setSupplementalBackgrounds([FirstRunBackground(id: "shader:aurora", name: "Aurora")])
        await Self.until { events.last?["makeItYours"]?["backgrounds"]?.arrayValue?.last?["id"] == "shader:aurora" }
        #expect(events.last?["makeItYours"]?["backgrounds"]?.arrayValue?.last?["id"] == "shader:aurora")
        state.selectStep(.workStyle)
        await Self.until { events.last?["step"] == "workStyle" }
        #expect(events.last?["step"] == "workStyle")
        #expect(events.last?["makeItYours"]?["density"] == "comfortable")
    }

    @Test func noneRestoresThePlainWindowAndSwitchingPicturesKeepsTheBlur() async {
        let original = FirstRunChoices(workStyle: .terminal, density: "cozy", background: nil,
                                       opacity: 0.8, material: .frosted)
        let source = Source(original)
        let step = MakeItYoursStepModel(source: source)
        step.start()
        defer { step.stop() }
        await Self.until { step.loaded }
        for material in FirstRunMaterial.allCases {
            #expect(step.setBackground("daily"))
            step.setMaterial(material)
            #expect(step.setBackground("hokusai-great-wave"))
            #expect(source.current.material == material)
            let count = source.applied.count
            #expect(step.setBackground(nil))
            #expect(source.applied.count == count + 1)
            #expect(source.current == original)
        }
    }

    @Test func noneRemovesTheWallpaperAndBlurInOneFileWrite() async throws {
        let (settings, writer, url) = try await countedSettings(#"{"appearance":{"background":"daily","backgroundBlur":"glass"}}"#)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let source = FirstRunChoicesSettingsSource(settings: { settings })
        let step = MakeItYoursStepModel(source: source)
        step.start()
        defer { step.stop() }
        step.setMaterial(.glassClear)
        await source.settled()
        let count = writer.publishes
        #expect(step.setBackground(nil))
        await source.settled()
        #expect(writer.publishes == count + 1)
        let file = try JSONC.parse(String(contentsOf: url, encoding: .utf8))
        #expect(file.value(at: ["appearance", "background"]) == nil)
        #expect(file.value(at: ["appearance", "backgroundBlur"]) == nil)
        #expect(source.currentChoices().material == nil)
    }

    @Test func removingArtRestoresPlainWindowWithoutResettingOtherChoices() async throws {
        for opacity in [1.0, 0.8] {
            let (settings, _, url) = try await countedSettings("{\"appearance\":{\"backgroundOpacity\":\(opacity)}}")
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let source = FirstRunChoicesSettingsSource(settings: { settings })
            source.markOpened()
            await source.settled()
            let plain = source.currentChoices()
            var art = plain
            art.background = "daily"
            art.density = "spacious"
            source.apply(art, from: plain)
            await source.settled()
            var blurred = art
            blurred.material = FirstRunMaterial(rawValue: "glass-clear")
            source.apply(blurred, from: art)
            await source.settled()
            var back = plain
            back.density = art.density
            source.apply(back, from: blurred)
            await source.settled()
            let file = try JSONC.parse(String(contentsOf: url, encoding: .utf8))
            #expect(file.value(at: ["appearance", "backgroundOpacity"])?.doubleValue == opacity)
            #expect(file.value(at: ["appearance", "backgroundBlur"]) == nil)
            #expect(file.value(at: ["appearance", "density"])?.stringValue == "spacious")
        }
    }
}
