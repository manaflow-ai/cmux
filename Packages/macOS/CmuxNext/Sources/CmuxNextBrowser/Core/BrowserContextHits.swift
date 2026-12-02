public import Foundation

/// Chromium's link, image and selection rows, run by the cmux rows'
/// actions (`BrowserHitMenu` in the App), so both engines run one action and
/// the palette, CLI and MCP run the same one. Chrome's rows stay as Chrome
/// shows them (title, place, separators, enabled state); only what a chosen
/// row runs is cmux's.
extension BrowserContextMenuItem {
    /// Chromium command ids (chrome/app/chrome_command_ids.h) that a cmux
    /// row replaces, with the catalog action of that row.
    enum ChromiumCommand {
        static let link: [Int: String] = [
            50100: "browser.link.openInNewTab", // IDC_CONTENT_CONTEXT_OPENLINKNEWTAB
            50101: "browser.link.openInNewWindow", // IDC_CONTENT_CONTEXT_OPENLINKNEWWINDOW
            50102: "browser.link.openInIncognitoWindow", // IDC_CONTENT_CONTEXT_OPENLINKOFFTHERECORD
            50103: "browser.link.saveAs", // IDC_CONTENT_CONTEXT_SAVELINKAS
            50104: "browser.link.copy", // IDC_CONTENT_CONTEXT_COPYLINKLOCATION
            50105: "browser.link.copy", // IDC_CONTENT_CONTEXT_COPYEMAILADDRESS (a mailto: link)
            50111: "browser.link.openInSplit", // IDC_CONTENT_CONTEXT_OPENLINKSPLITVIEW, Open Link in Split View
        ]
        /// Only when cmux read the link's text: otherwise Chromium's row
        /// (which knows the text) stays.
        static let linkText: [Int: String] = [
            50107: "browser.link.copyText", // IDC_CONTENT_CONTEXT_COPYLINKTEXT
        ]
        /// Only for an image with an address: a canvas uses the same Save
        /// and Copy ids, and no cmux row replaces them there.
        static let image: [Int: String] = [
            50120: "browser.image.saveAs", // IDC_CONTENT_CONTEXT_SAVEIMAGEAS
            50121: "browser.image.copyAddress", // IDC_CONTENT_CONTEXT_COPYIMAGELOCATION
            50122: "browser.image.copy", // IDC_CONTENT_CONTEXT_COPYIMAGE
            50123: "browser.image.openInNewTab", // IDC_CONTENT_CONTEXT_OPENIMAGENEWTAB
            50125: "browser.image.openInNewTab", // IDC_CONTENT_CONTEXT_OPEN_ORIGINAL_IMAGE_NEW_TAB
        ]
        /// Only for a selection outside editable fields (there Chromium's
        /// Cut, Copy and Paste stay together) that is not only white space
        /// (cmux shows no selection rows for it).
        static let selection: [Int: String] = [
            50150: "browser.selection.copy", // IDC_CONTENT_CONTEXT_COPY
            50165: "browser.selection.lookUp", // IDC_CONTENT_CONTEXT_LOOK_UP
            50191: "browser.selection.search", // IDC_CONTENT_CONTEXT_SEARCHWEBFOR
            50192: "browser.selection.search", // IDC_CONTENT_CONTEXT_SEARCHWEBFORNEWTAB
        ]

        /// Page rows a cmux page-menu row runs, on every right-click: Print is cmux's print (the palette's and the CLI's).
        static let page: [Int: String] = [
            35003: "browserPrint", // IDC_PRINT, Print…
        ]
        /// Rows that open a Chromium window: the host runs its action behind them or drops them, never Chromium.
        static let chromiumWindow: Set<Int> = [
            50101, // IDC_CONTENT_CONTEXT_OPENLINKNEWWINDOW
            50111, // IDC_CONTENT_CONTEXT_OPENLINKSPLITVIEW
        ]

        /// The Chromium rows a cmux row replaces for `target`, by id, with
        /// the replacing action.
        static func replaced(for target: BrowserContextMenuTarget) -> [Int: String] {
            var result: [Int: String] = [:]
            func add(_ table: [Int: String]) { result.merge(table) { first, _ in first } }
            if target.linkURL != nil {
                add(link)
                if !target.linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { add(linkText) }
            }
            if target.imageURL != nil { add(image) }
            if !target.isEditable, !target.selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { add(selection) }
            return result
        }
    }

    /// Pure: the Chromium command ids that cmux rows replace for `target`,
    /// each with the catalog action (`ActionID`) of the row that replaces it.
    public static func replacedChromiumRows(for target: BrowserContextMenuTarget) -> [Int: String] {
        ChromiumCommand.replaced(for: target)
    }

    /// Pure: Chromium's top-level `items` as Chrome shows them, each row a
    /// cmux row replaces for `target` (and Print, ``ChromiumCommand/page``)
    /// marked with that row's action (``replacement``). No row moves, goes
    /// or changes its title here; the builder drops a marked row the host has
    /// no row for.
    public static func withHitActions(_ items: [BrowserContextMenuItem], for target: BrowserContextMenuTarget) -> [BrowserContextMenuItem] {
        let replaced = ChromiumCommand.replaced(for: target).merging(ChromiumCommand.page) { hit, _ in hit }
        return items.map { item in
            var item = item
            if item.kind != .separator { item.replacement = replaced[item.id] }
            return item
        }
    }

    /// Replacing actions whose cmux row keeps its own title: the search row names the omnibar's engine, the
    /// one that runs it (Chromium's names Chromium's default engine).
    static let keepsCmuxTitle: Set<String> = ["browser.selection.search"]

    /// Replacing actions whose Chrome row Chromium still runs when the host has no row for it: the page rows.
    static let runsInChromiumWithoutHostRow = Set(ChromiumCommand.page.values)

    /// Pure: `items` (Chromium's model for a page with no host rows) without the rows that would open a
    /// Chromium window (``ChromiumCommand/chromiumWindow``), with no stray separators.
    public static func withoutChromiumWindowRows(_ items: [BrowserContextMenuItem]) -> [BrowserContextMenuItem] {
        visibleItems(items.filter { !ChromiumCommand.chromiumWindow.contains($0.id) })
    }
}

extension BrowserContextMenuTarget {
    /// The `contextmenu` event's report from WebKit's hit script
    /// (`WebKitContextHit`): `{link, linkText, image, selection, editable}`.
    /// Nil for anything else.
    public static func webKitHit(_ body: Any) -> BrowserContextMenuTarget? {
        guard let object = body as? [String: Any] else { return nil }
        func url(_ key: String) -> URL? {
            (object[key] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        }
        let image = url("image")
        return BrowserContextMenuTarget(linkURL: url("link"), linkText: object["linkText"] as? String ?? "", sourceURL: image,
                                        imageURL: image, selection: object["selection"] as? String ?? "",
                                        isEditable: object["editable"] as? Bool ?? false)
    }
}
