import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Regression tests for manaflow-ai/cmux#77099: CEF's `CefFileDialogManager::SelectFileDoneByDelegateCallback`
/// always passes filter index 0 to `ui::SelectFileDialog::Listener::FileSelected(file, 0)`, which causes
/// Chromium's `SavePackageFilePicker` (`IDC_SAVE_PAGE`) to read `save_types_[0] == SAVE_PAGE_TYPE_UNKNOWN (-1)`
/// and hit `NOTREACHED()` (SIGTRAP) in `SavePackage::Init`.
@MainActor
@Suite(.serialized, .inTreePagesHeld) struct CEFFileDialogSavePackageTests {
    // MARK: Detection

    @Test func detectsSavePackageDialogsByModeAndMhtmlFilter() {
        #expect(CEFRuntime.isUnsafeSavePackageDialog(mode: 3, acceptTypes: [".mhtml"]))
        #expect(CEFRuntime.isUnsafeSavePackageDialog(mode: 3, acceptTypes: [".MHTML"]))
        #expect(CEFRuntime.isUnsafeSavePackageDialog(mode: 3, acceptTypes: [".html;.mht"]))
        #expect(!CEFRuntime.isUnsafeSavePackageDialog(mode: 0, acceptTypes: [".mhtml"]))
        #expect(!CEFRuntime.isUnsafeSavePackageDialog(mode: 1, acceptTypes: [".mhtml"]))
        #expect(!CEFRuntime.isUnsafeSavePackageDialog(mode: 2, acceptTypes: [".mhtml"]))
        #expect(!CEFRuntime.isUnsafeSavePackageDialog(mode: 3, acceptTypes: [".png", "image/png"]))
        #expect(!CEFRuntime.isUnsafeSavePackageDialog(mode: 3, acceptTypes: []))
    }

    // MARK: Suggested filename

    @Test func suggestedSaveFilenamePrefersExplicitPathThenExtensionThenTitle() throws {
        let htmlPage = try #require(URL(string: "https://example.com/posts/hello"))
        let directImage = try #require(URL(string: "https://example.com/media/photo.png"))
        let rootURL = try #require(URL(string: "https://example.com/"))

        #expect(CEFTab.suggestedSaveFilename(for: htmlPage, pageTitle: "Ignored", suggestedPath: "/tmp/Custom Name.html") == "Custom Name.html")
        #expect(CEFTab.suggestedSaveFilename(for: directImage, pageTitle: "photo.png (800x600)") == "photo.png")
        #expect(CEFTab.suggestedSaveFilename(for: htmlPage, pageTitle: "My Article") == "My Article.html")
        #expect(CEFTab.suggestedSaveFilename(for: htmlPage, pageTitle: "Already.html") == "Already.html")
        #expect(CEFTab.suggestedSaveFilename(for: htmlPage, pageTitle: "A:B/C") == "A-B-C.html")
        #expect(CEFTab.suggestedSaveFilename(for: htmlPage, pageTitle: nil) == "hello.html")
        #expect(CEFTab.suggestedSaveFilename(for: rootURL, pageTitle: "   ") == "example.com.html")
    }

    // MARK: Defense in depth on FILE_DIALOG

    @Test func unsafeSavePackageFileDialogCancelsCefCallbackAndFallsBackToSafeSavePanel() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.attachedTab(url: "https://example.com/gallery", title: "Gallery")
        defer { tab.close() }

        var panelPrompted: (name: String, directory: URL?)?
        rig.runtime.presentSavePanel = { name, directory, _, finish in
            panelPrompted = (name, directory)
            finish(nil)
        }

        rig.runtime.handle(.fileDialog(browser: Rig.browser, dialogID: 42, mode: 3,
                                       acceptTypes: [".mhtml"], defaultPath: "/tmp/Gallery.html"))

        #expect(SaveShimLog.fileDialogAnswers == [.init(dialogID: 42, multiple: 0, paths: "")],
                "CEF callback must be cancelled immediately and never answered with a path")
        #expect(rig.runtime.fileDialogTrace.last == "save_package_cancelled")
        #expect(rig.runtime.fileDialogTrace.answered == "cancel")
        #expect(panelPrompted?.name == "Gallery.html")
        #expect(panelPrompted?.directory?.path(percentEncoded: false) == "/tmp")
    }

    @Test func ordinaryShowSaveFilePickerStillAnswersCefCallbackWithChosenPath() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.attachedTab(url: "https://example.com/editor", title: "Editor")
        defer { tab.close() }

        let chosen = URL(fileURLWithPath: "/tmp/exported.png")
        rig.runtime.presentSavePanel = { _, _, _, finish in finish(chosen) }

        rig.runtime.handle(.fileDialog(browser: Rig.browser, dialogID: 99, mode: 3,
                                       acceptTypes: [".png"], defaultPath: "/tmp/canvas.png"))

        #expect(SaveShimLog.fileDialogAnswers == [.init(dialogID: 99, multiple: 0, paths: "/tmp/exported.png")])
        #expect(rig.runtime.fileDialogTrace.last == "save_panel")
        #expect(rig.runtime.fileDialogTrace.answered == "1 file(s)")
    }

    // MARK: Save Page As command (Cmd+S / menu / palette)

    @Test func savePageAsInTreeBypassesChromiumSavePackageAndOpensSafeSavePanel() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.attachedTab(url: "https://example.com/image.png", title: "image.png")
        defer { tab.close() }

        var promptedName: String?
        rig.runtime.presentSavePanel = { name, _, _, finish in
            promptedName = name
            finish(nil)
        }

        #expect(BrowserPageCommand(tab).run(.saveAs))
        #expect(SaveShimLog.pageCommands.isEmpty, "in-tree Save Page As must not invoke IDC_SAVE_PAGE / SavePackageFilePicker")
        #expect(promptedName == "image.png")
    }

    @Test func savePageAsInTreeRefusesUnsavableURLWithoutCallingChromium() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.attachedTab(url: "about:blank", title: "")
        defer { tab.close() }

        var prompted = false
        rig.runtime.presentSavePanel = { _, _, _, finish in
            prompted = true
            finish(nil)
        }

        #expect(!BrowserPageCommand(tab).run(.saveAs))
        #expect(SaveShimLog.pageCommands.isEmpty)
        #expect(!prompted)
    }

    @Test func savePageAsChildWindowStillUsesChromiumPageCommand() throws {
        InTreePages.shared.setForTesting(requested: false, engine: .supported)
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.attachedTab(url: "https://example.com/page", title: "Page")
        defer { tab.close() }

        #expect(BrowserPageCommand(tab).run(.saveAs))
        #expect(SaveShimLog.pageCommands == [.init(browser: Rig.browser, command: BrowserPageCommand.Command.saveAs.rawValue)])
    }

    // MARK: Right-click context menu "Save As…" (IDC_SAVE_PAGE = 35004)

    @Test func contextMenuSaveAsInTreeDismissesChromiumAndOpensSafeSavePanel() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.attachedTab(url: "https://example.com/article", title: "My Page")
        defer { tab.close() }
        let delegate = CaptureDelegate()
        tab.delegate = delegate

        var promptedName: String?
        rig.runtime.presentSavePanel = { name, _, _, finish in
            promptedName = name
            finish(nil)
        }

        let itemsJSON = #"[{"id":35004,"label":"Save &As...","type":"command","visible":true}]"#
        let paramsJSON = #"{"page_url":"https://example.com/article"}"#
        rig.runtime.showContextMenu(browser: Rig.browser, token: 77, x: 10, y: 10, itemsJSON: itemsJSON, paramsJSON: paramsJSON)

        let request = try #require(delegate.contextMenuRequest)
        request.complete(CEFRuntime.chromiumSavePageCommandID)

        #expect(SaveShimLog.contextMenuResults == [.init(token: 77, command: -1)],
                "Chromium must receive cancel (-1) instead of 35004 so SavePackageFilePicker never starts")
        #expect(promptedName == "My Page.html")
    }

    @Test func contextMenuSaveAsChildWindowForwardsCommandToChromium() throws {
        InTreePages.shared.setForTesting(requested: false, engine: .supported)
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.attachedTab(url: "https://example.com/article", title: "My Page")
        defer { tab.close() }
        let delegate = CaptureDelegate()
        tab.delegate = delegate

        let itemsJSON = #"[{"id":35004,"label":"Save &As...","type":"command","visible":true}]"#
        let paramsJSON = #"{"page_url":"https://example.com/article"}"#
        rig.runtime.showContextMenu(browser: Rig.browser, token: 78, x: 10, y: 10, itemsJSON: itemsJSON, paramsJSON: paramsJSON)

        let request = try #require(delegate.contextMenuRequest)
        request.complete(CEFRuntime.chromiumSavePageCommandID)

        #expect(SaveShimLog.contextMenuResults == [.init(token: 78, command: 35004)])
    }

    // MARK: Fixtures

    @MainActor private final class CaptureDelegate: BrowserTabDelegate {
        var contextMenuRequest: BrowserContextMenuRequest?
        func browserTab(_ tab: any BrowserTab, didRequest intent: BrowserTabIntent) {
            if case .contextMenu(let request) = intent { contextMenuRequest = request }
        }
    }

    @MainActor private final class Rig {
        static let browser: Int32 = 23
        let runtime: CEFRuntime
        let root: URL

        init() throws {
            SaveShimLog.reset()
            root = FileManager.default.temporaryDirectory.appending(path: "cef-save-pkg-\(UUID().uuidString)", directoryHint: .isDirectory)
            runtime = CEFRuntime(shim: try SaveShimLog.library(), storage: CEFProfileStorage(root: root))
        }

        func attachedTab(url: String, title: String) throws -> CEFTab {
            let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(tab)
            host.ensureCreated(tab)
            let request = try #require(runtime.pendingWindows.keys.first)
            runtime.handle(.afterCreated(browser: Self.browser, request: request, window: 1))
            try #require(tab.browserID == Self.browser)
            runtime.handle(.address(browser: Self.browser, url: url))
            if !title.isEmpty { runtime.handle(.title(browser: Self.browser, title: title)) }
            SaveShimLog.reset()
            return tab
        }

        func close() {
            try? FileManager.default.removeItem(at: root)
            Self.kept.append(self)
        }

        static var kept: [Rig] = []
    }
}

private nonisolated enum SaveShimLog {
    struct FileDialogAnswer: Equatable {
        let dialogID: Int32
        let multiple: Int32
        let paths: String
    }

    struct PageCommandCall: Equatable {
        let browser: Int32
        let command: Int32
    }

    struct ContextMenuResult: Equatable {
        let token: Int32
        let command: Int32
    }

    nonisolated(unsafe) static var fileDialogAnswers: [FileDialogAnswer] = []
    nonisolated(unsafe) static var pageCommands: [PageCommandCall] = []
    nonisolated(unsafe) static var contextMenuResults: [ContextMenuResult] = []

    static func reset() {
        fileDialogAnswers = []
        pageCommands = []
        contextMenuResults = []
    }

    static func library() throws -> CEFShimLibrary {
        let version: @convention(c) () -> Int32 = { 39 }
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let answer: @convention(c) (Int32, Int32, UnsafePointer<CChar>?) -> Int32 = saveShimFileDialogAnswer
        let pageCommand: @convention(c) (Int32, Int32) -> Int32 = saveShimPageCommand
        let contextMenuDone: @convention(c) (Int32, Int32, Int32) -> Void = saveShimContextMenuDone
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_fork_api_version": unsafeBitCast(version, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_file_dialog_answer": unsafeBitCast(answer, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_page_command": unsafeBitCast(pageCommand, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_context_menu_done": unsafeBitCast(contextMenuDone, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}

private func saveShimFileDialogAnswer(
    _ dialogID: Int32,
    _ multiple: Int32,
    _ paths: UnsafePointer<CChar>?
) -> Int32 {
    SaveShimLog.fileDialogAnswers.append(.init(
        dialogID: dialogID,
        multiple: multiple,
        paths: paths.map { String(cString: $0) } ?? ""
    ))
    return 1
}

private func saveShimPageCommand(_ browser: Int32, _ command: Int32) -> Int32 {
    SaveShimLog.pageCommands.append(.init(browser: browser, command: command))
    return 1
}

private func saveShimContextMenuDone(_ token: Int32, _ command: Int32, _: Int32) {
    SaveShimLog.contextMenuResults.append(.init(token: token, command: command))
}
