public import Foundation

/// The page side of design mode: classic's `BrowserDesignModeRuntime.js` with cmux-next's comment
/// bubble and numbered pins, and the calls cmux-next makes into it. It runs only in cmux's isolated world, so a page can neither call
/// it nor post as it.
public nonisolated struct BrowserDesignModeScript: Sendable {
    /// The handler name the runtime posts to (`webkit.messageHandlers.cmuxDesignMode`).
    public static let channel = "cmuxDesignMode"
    /// The DevTools binding Chromium's isolated world posts through (``chromiumPrelude``).
    public static let chromiumBinding = "cmuxDesignModePost"

    private let resourceURL: URL?
    private let reader: PackedBundleResource

    public init() {
        let reader = PackedBundleResource()
        self.init(resourceURL: reader.url(forResource: "BrowserDesignModeRuntime", withExtension: "js"), reader: reader)
    }

    init(resourceURL: URL?, reader: PackedBundleResource = PackedBundleResource()) {
        self.resourceURL = resourceURL
        self.reader = reader
    }

    /// The runtime's source.
    /// - Throws: A Cocoa file error when the bundled resource is missing or unreadable.
    public func runtime() throws -> String {
        guard let resourceURL else { throw CocoaError(.fileNoSuchFile) }
        let bytes = try reader.data(at: resourceURL)
        guard let text = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        return text
    }

    /// The script that installs the runtime if needed, gives its comment bubble the app's words and
    /// turns design mode on; it returns the runtime's first snapshot. In Chromium it first gives the
    /// world the WebKit-shaped handler the runtime posts to, backed by the ``chromiumBinding`` binding.
    public func enableScript(chromium: Bool, words: BrowserDesignModeStrings = BrowserDesignModeStrings()) throws -> String {
        var table: [String: Any] = ["placeholder": words.commentPlaceholder, "add": words.commentAdd, "save": words.commentSave,
                     "send": words.commentSend, "sending": words.threadSending, "sent": words.threadSent,
                     "answered": words.threadAnswered, "failed": words.threadFailed, "resolve": words.threadResolve,
                     "addButton": words.commentAddButton, "delete": words.commentDelete, "cancel": words.commentCancel,
                     "saveButton": words.commentSaveButton, "select": words.modeSelect, "region": words.modeRegion,
                     "draw": words.modeDraw, "erase": words.modeErase, "done": words.dockDone, "comment": words.menuComment,
                     "copy": words.menuCopy, "copyHTML": words.menuCopyHTML, "copySelector": words.menuCopySelector,
                     "selectParent": words.menuSelectParent, "copied": words.copied, "sendButton": words.dockSend,
                     "sendTo": words.dockSendTo, "move": words.dockMove]
        table["countForms"] = words.dockCountForms
        table["countLocale"] = words.dockLocale
        let configure = (try? JSONSerialization.data(withJSONObject: table, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return (chromium ? Self.chromiumPrelude : "") + "\n" + (try runtime())
            + "\n;globalThis.__cmuxDesignMode.configure(\(configure));globalThis.__cmuxDesignMode.enable();"
    }

    /// The page world's half of design mode: it reads React's fiber on an element (invisible from
    /// cmux's isolated world) when the runtime asks with a `cmux-annotate-probe` event, and answers in
    /// the element's `data-cmux-annotate` attribute: `{components, file, line}`, nearest component
    /// first. It answers nothing on a page without React. Installed once per document.
    public static let pageProbe = """
    (() => {
      if (window.__cmuxAnnotateProbe) return true;
      window.__cmuxAnnotateProbe = true;
      const nameOf = (type) => typeof type === "function" ? (type.displayName || type.name)
        : (type && typeof type === "object" ? (type.displayName || type.render?.displayName || type.render?.name) : null);
      window.addEventListener("cmux-annotate-probe", (event) => {
        let node = event.target;
        for (let hops = 0; node && node.nodeType === 1 && hops < 8; hops += 1, node = node.parentElement) {
          const key = Object.keys(node).find((name) => name.startsWith("__reactFiber$"));
          if (!key) continue;
          const components = [];
          let source = null;
          for (let fiber = node[key], steps = 0; fiber && components.length < 4 && steps < 64; fiber = fiber.return, steps += 1) {
            const name = nameOf(fiber.type);
            if (typeof name === "string" && name.length > 1 && !components.includes(name)) components.push(name);
            const hint = fiber._debugSource;
            if (!source && hint && typeof hint.fileName === "string") source = { file: hint.fileName, line: hint.lineNumber };
          }
          if (!components.length && !source) return;
          try {
            event.target.setAttribute("data-cmux-annotate",
              JSON.stringify({ components, file: source && source.file, line: source && source.line }));
          } catch (_) {}
          return;
        }
      }, true);
      return true;
    })();
    """

    /// Turns design mode off and restores every edit; harmless when it is not on.
    public static let disableScript = "globalThis.__cmuxDesignMode?.destroy(); true"

    /// Chromium's isolated world has no `webkit.messageHandlers`: route the runtime's
    /// `postMessage` to the DevTools binding as JSON.
    static let chromiumPrelude = """
    (() => {
      if (globalThis.webkit?.messageHandlers?.\(channel)) return;
      const post = (message) => { try { globalThis.\(chromiumBinding)(JSON.stringify(message)); } catch (_) {} };
      globalThis.webkit = { messageHandlers: { \(channel): { postMessage: post } } };
    })();
    """
}
