import CmuxNextBrowser
import CmuxNextControl
import CmuxNextSettings
import Foundation
import AppKit

// `debug.downloads` (DEBUG builds): the App's downloads list, oldest first, each row's id, file name, status,
// progress and what the Downloads menu offers for it, and `folder`, where a download with no chosen file goes
// (CMUX_NEXT_DOWNLOADS_DIR when set; scripts/cmux-next/kit_downloads.py). `pause`, `resume`, `retry` or `cancel`
// (a row's id) first runs that menu item on the row, as a click there does. `hover` (a row index of the open Chrome
// bubble, newest first; -1 none) shows that row's buttons as the pointer does. `bubble` is the open Chrome bubble:
// partial (the auto bubble) or not, its card frame (screen points) and each row's file name, status line and buttons.
enum DebugDownloads {
    static func register(on router: ControlRouter?, services: AppServices) {
        #if DEBUG || CMUX_BENCH_HOOKS
        router?.register([
            .mainActor("debug.downloads") { [weak services] call in
                guard let list = services?.cache.pageRequests.downloads else { return .value(.null) }
                return .value(handle(call.params, list: list))
            },
        ])
        #endif
    }
}

#if DEBUG || CMUX_BENCH_HOOKS
extension DebugDownloads {
    static func handle(_ params: [String: JSONValue], list: BrowserDownloadList, folder: URL = DownloadDestination.defaultDirectory) -> JSONValue {
        let row = { (key: String) in params[key]?.stringValue.flatMap { id in list.items.first { $0.id.uuidString == id } } }
        // "all" pauses or cancels every running download (captures, which cannot know an id ahead).
        for item in list.items where item.status == .inProgress {
            if params["pause"]?.stringValue == "all" { item.setPaused(true) }
            if params["cancel"]?.stringValue == "all" { item.cancel() }
        }
        if let item = row("pause") { item.setPaused(true) }
        if let item = row("resume") { item.setPaused(false) }
        if let item = row("retry") { list.retry(item) }
        if let item = row("cancel") { item.cancel() }
        let popup = BrowserDownloadsPopup.shared
        if let hover = params["hover"]?.intValue, let bubble = popup.chromeBubble {
            for (index, view) in bubble.rowViews.enumerated() { view.setHovering(index == hover) }
            bubble.layoutSubtreeIfNeeded()
        }
        var bubble: JSONValue = .null
        if let view = popup.chromeBubble, let frame = popup.shownFrame {
            bubble = .object([
                "partial": .bool(view.partial),
                "frame": .array([frame.minX, frame.minY, frame.width, frame.height].map { .number(Double($0)) }),
                "rows": .array(view.rowViews.map { row in
                    .object(["filename": .string(row.download.filename), "status": .string(row.statusText),
                             "buttons": .array(row.buttonIDs.map(JSONValue.string))])
                }),
            ])
        }
        return .object(["downloads": .array(list.items.map(report)), "folder": .string(folder.path(percentEncoded: false)),
                        "popup_shown": .bool(popup.isShown), "bubble": bubble])
    }

    private static func report(_ item: BrowserDownload) -> JSONValue {
        let status = switch item.status {
        case .inProgress: "inProgress"
        case .finished: "finished"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .blocked: "blocked"
        }
        return .object([
            "id": .string(item.id.uuidString),
            "filename": .string(item.filename),
            "status": .string(status),
            "paused": .bool(item.isPaused),
            "canPause": .bool(item.canPause),
            "canRetry": .bool(item.canRetry),
            "received": .number(Double(item.receivedBytes)),
            "total": item.totalBytes.map { .number(Double($0)) } ?? .null,
            "destination": item.destination.map { .string($0.path(percentEncoded: false)) } ?? .null,
        ])
    }
}
#endif
