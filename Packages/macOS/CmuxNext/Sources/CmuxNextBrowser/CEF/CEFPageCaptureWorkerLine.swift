import Foundation

/// One line of the page capture worker (`cmux-screen-sharing __browser-capture`, through the shim): a JSON object
/// with one key, the line's kind, whose value is its body. ``CEFPageCaptureLines`` reads it off the main actor, and
/// ``CEFPageCapture/workerSaid(_:sink:)`` acts on it there.
nonisolated enum CEFPageCaptureWorkerLine: Equatable, Sendable {
    case ready
    /// The worker's channel closed (the shim's own `{"gone":{}}`).
    case gone
    /// Whether the helper may record the screen (nil: the line did not say).
    case permissions(screenRecording: Bool?)
    /// The answer to `sources` request `id`: the displays (main first) and windows it can share.
    case sources(id: Int32?, [BrowserCaptureSource])
    /// An error: its code, the request kind it answers (`of`), that request's number, and whether the line named
    /// a request at all (`id` present, whatever its type).
    case error(code: String?, of: String?, id: Int32?, namesRequest: Bool)
    /// The helper's Location Services status, on a session's open and on every change.
    case location(status: Int, services: Bool)
    /// A refused location session; only a refused session open names a request (and its tab's browser).
    case locationRefused(namesRequest: Bool, browser: Int32?)
    /// started, stopped, ended, position, location_error and kinds this build does not know: the shim acts on them.
    case other(String)

    /// The line `json`, or nil when it is not one object with one key whose value is an object.
    init?(json: String) {
        guard let line = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], line.count == 1,
              let first = line.first, let body = first.value as? [String: Any] else { return nil }
        func int32(_ key: String) -> Int32? { (body[key] as? NSNumber)?.int32Value }
        switch first.key {
        case "ready": self = .ready
        case "gone": self = .gone
        case "permissions": self = .permissions(screenRecording: body["screen_recording"] as? Bool)
        case "sources": self = .sources(id: int32("id"), Self.sources(body))
        case "error":
            self = .error(code: body["code"] as? String, of: body["of"] as? String, id: int32("id"),
                          namesRequest: body["id"] != nil)
        case "location":
            self = .location(status: (body["status"] as? NSNumber)?.intValue ?? 0, services: body["services"] as? Bool ?? true)
        case "location_refused": self = .locationRefused(namesRequest: body["id"] != nil, browser: int32("browser"))
        default: self = .other(first.key)
        }
    }

    /// The displays (main first) and windows of a `sources` answer.
    static func sources(_ body: [String: Any]) -> [BrowserCaptureSource] {
        func number(_ item: [String: Any], _ key: String) -> Int { (item[key] as? NSNumber)?.intValue ?? 0 }
        let displays = (body["displays"] as? [[String: Any]] ?? []).compactMap { item -> BrowserCaptureSource? in
            guard let id = item["id"] as? String else { return nil }
            return BrowserCaptureSource(id: id, kind: .display, title: "", width: number(item, "width"), height: number(item, "height"),
                                        isMain: item["main"] as? Bool ?? false)
        }
        let windows = (body["windows"] as? [[String: Any]] ?? []).compactMap { item -> BrowserCaptureSource? in
            guard let id = item["id"] as? String, let title = item["title"] as? String, !title.isEmpty else { return nil }
            return BrowserCaptureSource(id: id, kind: .window, title: title, width: number(item, "width"), height: number(item, "height"))
        }
        return displays.filter(\.isMain) + displays.filter { !$0.isMain } + windows
    }
}
