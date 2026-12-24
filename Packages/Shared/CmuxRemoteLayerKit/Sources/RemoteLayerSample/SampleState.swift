import AppKit

/// What a pane of the sample keeps for its tab: the presses, checkbox, slider and typed text, so two panes of the one
/// process show two states and each comes back as it was.
struct SampleState: Codable, Equatable {
    /// The tab's link, to ask cmux about it later.
    var link: URL
    var presses = 0
    var checked = false
    var level = 0.5
    var text = ""
}

/// The sample's own files, one per tab, named by the tab's id (PROTOCOL.md, "Tabs that last"). Every cmux on this Mac
/// that runs the sample shares the folder; the links in the files say whose tab each is.
struct SampleFiles {
    var folder = URL.applicationSupportDirectory.appending(path: "cmux-helper-sample/tabs", directoryHint: .isDirectory)

    private func file(_ tab: String) -> URL { folder.appending(path: tab + ".json", directoryHint: .notDirectory) }

    func load(_ tab: String) -> SampleState? {
        (try? Data(contentsOf: file(tab))).flatMap { try? JSONDecoder().decode(SampleState.self, from: $0) }
    }

    func save(_ state: SampleState, for tab: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file(tab), options: .atomic)
    }

    /// Each saved tab's link, with its file.
    private var saved: [(link: URL, file: URL)] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).compactMap { file in
            load(file.deletingPathExtension().lastPathComponent).map { ($0.link, file) }
        }
    }

    var links: [URL] { saved.map(\.link) }

    func delete(_ link: URL) {
        for (saved, file) in saved where saved == link { try? FileManager.default.removeItem(at: file) }
    }
}

extension SampleView {
    /// Shows what the tab saved, then saves each change. A tab that does not last (`instance` nil) saves nothing.
    func keep(_ tab: String?, link: URL?, temporary: String?, in files: SampleFiles) {
        guard let tab, let link else { return log("tab: not kept (\(temporary ?? "no lasting tab"))") }
        log("tab: \(link.absoluteString)")
        if let state = files.load(tab) { show(state) }
        save = { [weak self] in
            guard let self else { return }
            let state = SampleState(link: link, presses: presses, checked: checkbox.state == .on, level: slider.doubleValue, text: field.stringValue)
            do { try files.save(state, for: tab) } catch { log("tab: not saved: \(error.localizedDescription)") }
        }
    }

    private func show(_ state: SampleState) {
        presses = state.presses
        button.title = presses == 0 ? "Press Me" : "Pressed \(presses)"
        checkbox.state = state.checked ? .on : .off
        slider.doubleValue = state.level
        field.stringValue = state.text
    }
}
