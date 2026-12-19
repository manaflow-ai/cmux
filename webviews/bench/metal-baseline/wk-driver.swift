// The transcript baseline's WebKit arm: one real WKWebView in a shown window, driven line by line over stdin by
// webviews/bench/metal-baseline/run.ts (the same commands drive the Chromium arm through Playwright). The page
// renders at the display's full rate, as the app's agent pane does by default (adaptive rate: WebKit's
// PreferPageRenderingUpdatesNear60FPSEnabled off, CmuxNextDesign/WebKitFeatures.swift).
//
//   swiftc -O webviews/bench/metal-baseline/wk-driver.swift -o /tmp/mb-wk
//
// Commands (one JSON object a line); each answers one JSON line `{"ok":..., ...}`:
//   {"op":"open","url":U,"width":1440,"height":900,"dark":false,"probe":"<js>"}   window + page; answers at commit
//   {"op":"eval","js":"return 1"}        callAsyncJavaScript in the page world; {"value":...}
//   {"op":"pid"}                         the page's WebContent process id
//   {"op":"dark","on":true}              the window's appearance
//   {"op":"shot","path":P}               a PNG of the page as drawn
//   {"op":"record","dir":D,"fps":30}     PNG snapshots into D until {"op":"record_stop"}
//   {"op":"close"}
import AppKit
import Foundation
import WebKit

func reply(_ object: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])) ?? Data("{\"ok\":false}".utf8)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

extension WKPreferences {
    /// WebKit's named feature switch (SPI), as WebKitFeatures.swift sets it; false when this WebKit lacks it.
    func setFeature(_ key: String, enabled: Bool) -> Bool {
        let list = NSSelectorFromString("_features")
        let set = NSSelectorFromString("_setEnabled:forFeature:")
        let type: AnyObject = WKPreferences.self
        guard type.responds(to: list), let features = type.perform(list)?.takeUnretainedValue() as? [NSObject],
              let feature = features.first(where: { ($0.value(forKey: "key") as? String) == key }),
              let method = class_getInstanceMethod(WKPreferences.self, set) else { return false }
        typealias SetEnabled = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        unsafeBitCast(method_getImplementation(method), to: SetEnabled.self)(self, set, enabled, feature)
        return true
    }
}

final class Driver: NSObject, WKNavigationDelegate {
    var window: NSWindow?
    var webView: WKWebView?
    var recording: Task<Void, Never>?
    var committed: CheckedContinuation<Void, Never>?

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committed?.resume()
        committed = nil
    }

    @MainActor func handle(_ command: [String: Any]) async {
        let op = command["op"] as? String ?? ""
        switch op {
        case "open":
            let width = command["width"] as? Double ?? 1440
            let height = command["height"] as? Double ?? 900
            let config = WKWebViewConfiguration()
            let fullRate = config.preferences.setFeature("PreferPageRenderingUpdatesNear60FPSEnabled", enabled: false)
            if let probe = command["probe"] as? String {
                config.userContentController.addUserScript(WKUserScript(source: probe, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
            // On the fastest screen (a 120 Hz virtual display when run.ts holds one), at its top left.
            let screen = Self.fastestScreen()
            let origin = NSPoint(x: screen.frame.minX + 20, y: screen.frame.maxY - height - 40)
            let window = NSWindow(contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)), styleMask: [.titled, .resizable],
                                  backing: .buffered, defer: false, screen: screen)
            window.appearance = NSAppearance(named: (command["dark"] as? Bool ?? false) ? .darkAqua : .aqua)
            let webView = WKWebView(frame: window.contentView!.bounds, configuration: config)
            webView.autoresizingMask = [.width, .height]
            webView.navigationDelegate = self
            if #available(macOS 13.3, *) { webView.isInspectable = true }
            window.contentView = webView
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            self.window = window
            self.webView = webView
            let started = Date()
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                committed = done
                webView.load(URLRequest(url: URL(string: command["url"] as? String ?? "about:blank")!))
            }
            reply(["ok": true, "fullRate": fullRate, "commitMs": Date().timeIntervalSince(started) * 1000,
                   "screenFps": window.screen?.maximumFramesPerSecond ?? 0])
        case "eval":
            guard let webView else { return reply(["ok": false, "error": "no page"]) }
            do {
                let value = try await webView.callAsyncJavaScript(command["js"] as? String ?? "", arguments: [:], in: nil, contentWorld: .page)
                let safe: Any = value.flatMap { JSONSerialization.isValidJSONObject([$0]) ? $0 : String(describing: $0) } ?? NSNull()
                reply(["ok": true, "value": safe])
            } catch {
                reply(["ok": false, "error": String(describing: error)])
            }
        case "screens":
            let primary = NSScreen.screens.first?.frame.height ?? 0
            let fastest = Self.fastestScreen()
            reply(["ok": true, "screens": NSScreen.screens.map { screen in
                // Top-left global coordinates (Chromium's --window-position) and the refresh.
                ["x": screen.frame.minX, "y": primary - screen.frame.maxY, "w": screen.frame.width, "h": screen.frame.height,
                 "fps": screen.maximumFramesPerSecond, "fastest": screen == fastest]
            }])
        case "pid":
            let pid = (webView?.value(forKey: "_webProcessIdentifier") as? NSNumber)?.intValue ?? -1
            reply(["ok": pid > 0, "pid": pid, "self": Int(getpid())])
        case "dark":
            window?.appearance = NSAppearance(named: (command["on"] as? Bool ?? false) ? .darkAqua : .aqua)
            reply(["ok": true])
        case "shot":
            guard let webView, let path = command["path"] as? String else { return reply(["ok": false]) }
            let ok = await Self.snapshot(webView, to: path)
            reply(["ok": ok])
        case "record":
            guard let webView, let dir = command["dir"] as? String else { return reply(["ok": false]) }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let every = UInt64(1_000_000_000 / max(1, command["fps"] as? Double ?? 30))
            recording?.cancel()
            recording = Task { @MainActor in
                var n = 0
                while !Task.isCancelled {
                    let tick = DispatchTime.now().uptimeNanoseconds
                    _ = await Self.snapshot(webView, to: "\(dir)/f\(String(format: "%05d", n)).png")
                    n += 1
                    let spent = DispatchTime.now().uptimeNanoseconds - tick
                    if spent < every { try? await Task.sleep(nanoseconds: every - spent) }
                }
            }
            reply(["ok": true])
        case "record_stop":
            recording?.cancel()
            recording = nil
            reply(["ok": true])
        case "close":
            reply(["ok": true])
            exit(0)
        default:
            reply(["ok": false, "error": "unknown op \(op)"])
        }
    }

    @MainActor static func fastestScreen() -> NSScreen {
        NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond } ?? NSScreen.main!
    }

    @MainActor static func snapshot(_ webView: WKWebView, to path: String) async -> Bool {
        guard let image = try? await webView.takeSnapshot(configuration: nil), let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }
}

let driver = Driver()
NSApplication.shared.setActivationPolicy(.regular)
Thread.detachNewThread {
    while let line = readLine(strippingNewline: true) {
        guard let data = line.data(using: .utf8), let command = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            reply(["ok": false, "error": "bad line"])
            continue
        }
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            await driver.handle(command)
            done.signal()
        }
        done.wait()
    }
    exit(0)
}
NSApplication.shared.run()
