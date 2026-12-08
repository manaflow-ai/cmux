public import Foundation

/// The settings schema as data, for the owners and clients that are not
/// Swift: the daemon's config actor embeds it to validate writes, the web
/// Settings page and the Rust CLI and MCP render rows from it
/// (plans/cmux-next/settings-react.md section 2). Checked in at
/// `schemas/settings/settings-schema.json`; `SettingsSchemaExportTests`
/// fails when it is stale (`CMUX_UPDATE_ACTION_SURFACES=1` rewrites it).
///
/// `page` is the Settings page layout (categories, group cards, their order
/// and titles), so the web page and the GPUI client draw the same page.
///
/// Every text carries its string catalog key beside the English text, so a
/// client localizes from the same xcstrings files the app uses. Every row
/// carries values the Swift validator accepts and refuses, so another
/// validator can prove it agrees.
public struct SettingsSchemaExport {
    public nonisolated init() {}
    /// Format version of the file; bump on an incompatible change.
    public nonisolated let version = 1

    /// A key the export names that the string catalog does not have.
    public struct MissingKeys: Error, CustomStringConvertible {
        public let keys: [String]
        public var description: String { "keys not in Localizable.xcstrings: \(keys.joined(separator: ", "))" }
    }

    /// The keys of a string catalog (`.xcstrings` JSON).
    public nonisolated func catalogKeys(xcstrings data: Data) throws -> Set<String> {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let strings = root["strings"] as? [String: Any]
        else { throw CocoaError(.coderReadCorrupt) }
        return Set(strings.keys)
    }

    /// The export document as pretty, key-sorted JSON with a trailing newline,
    /// written by `DeterministicJSON` so it is the same on every toolchain.
    /// Throws `MissingKeys` when a text names a key `catalog` lacks.
    public nonisolated func json(catalog: Set<String>) throws -> String {
        var missing: Set<String> = []
        func text(_ text: String, _ key: String?) -> [String: Any] {
            if let key, !catalog.contains(key) { missing.insert(key) }
            return ["text": text, "key": key.map { $0 as Any } ?? NSNull()]
        }
        let sections: [[String: Any]] = SettingsSection.allCases.map { section in
            ["id": section.rawValue, "title": text(section.title, section.titleKey), "symbol": section.symbol]
        }
        let rows: [[String: Any]] = SettingsSchema.all.map { row(for: $0, text: text) }
        let page = page(text: text)
        // No schema_hash: the daemon computes it from the rows at load. A committed
        // hash line changed in every settings pull request, so no two merged (#21946).
        let document: [String: Any] = [
            "version": version,
            "sections": sections,
            "page": page,
            "rows": rows,
        ]
        guard missing.isEmpty else { throw MissingKeys(keys: missing.sorted()) }
        return try DeterministicJSON().string(document, pretty: true) + "\n"
    }

    /// The Settings page layout (`SettingsPageLayout`): categories in order,
    /// each with its group cards and the row keys of every card, resolved
    /// here so a client draws it without the claim rules.
    nonisolated func page(text: (String, String?) -> [String: Any]) -> [String: Any] {
        let categories: [[String: Any]] = SettingsPageLayout().categories().map { category in
            let spec = category.spec
            var entry: [String: Any] = [
                "id": spec.id,
                "title": text(spec.title.text, spec.title.key),
                "symbol": spec.symbol,
                "groups": category.groups.map { group in
                    ["key": group.key, "title": text(group.title.text, group.title.key), "rows": group.rows] as [String: Any]
                },
                "lead": spec.lead.map(\.rawValue),
                "trail": spec.trail.map(\.rawValue),
                "actions": spec.actions.map(\.rawValue),
                // Section ids, then old category ids (`theme`, `server`), that open this category.
                "aliases": spec.aliases.map(\.rawValue) + spec.legacyIDs,
            ]
            // Only DEV builds show it (the page asks the host); absent everywhere else.
            if spec.devOnly { entry["dev_only"] = true }
            return entry
        }
        // The sidebar's titled runs of categories; the untitled lead run has a null title. A
        // collapsed run (More) is drawn closed until opened; absent on every other run.
        let sidebarSections: [[String: Any]] = SettingsPageLayout.sidebarSections.map { section in
            var entry: [String: Any] = [
                "id": section.id,
                "title": section.title.map { text($0.text, $0.key) as Any } ?? NSNull(),
                "categories": section.categories.map(\.id),
            ]
            if section.collapsed { entry["collapsed"] = true }
            return entry
        }
        return [
            "default_category": SettingsPageLayout.defaultCategory,
            "categories": categories,
            "sidebar_sections": sidebarSections,
        ]
    }

    nonisolated func row(for descriptor: SettingDescriptor, text: (String, String?) -> [String: Any]) -> [String: Any] {
        let keys = descriptor.textKeys
        var row: [String: Any] = [
            "key": descriptor.id,
            "path": descriptor.path,
            "section": descriptor.section.rawValue,
            "group": text(descriptor.group, keys.group),
            "title": text(descriptor.title, keys.title),
            "help": descriptor.help.map { text($0, keys.help) as Any } ?? NSNull(),
            "summary": descriptor.summary.map { text($0, keys.summary) as Any } ?? NSNull(),
            "default": descriptor.defaultValue.map(foundation) ?? NSNull(),
            "default_label": descriptor.defaultLabel.map { text($0, keys.defaultLabel) as Any } ?? NSNull(),
            "placeholder": descriptor.placeholder.map { text($0.text, $0.key) as Any } ?? NSNull(),
            "keywords": descriptor.keywords,
            "agent_settable": SettingsSchema.agentSettable(descriptor) ?? false,
            "agent_refusal": SettingsSchema.agentRefusedKeys[descriptor.id].map { $0.rawValue as Any } ?? NSNull(),
            "kept_on_reset_all": SettingsSchema.keptOnResetAll.contains(descriptor.path),
            "consumers": descriptor.consumers.sorted().map(\.rawValue),
            "page_hidden": descriptor.page != .shown,
            "surfaces": descriptor.surfacePlan.exportObject,
        ]
        func choices(_ choices: [SettingChoice]) -> [[String: Any]] {
            // `summary` only on a choice that has one: every other row's export stays as it was.
            choices.map { choice in
                var exported: [String: Any] = ["value": choice.value, "title": text(choice.title, choice.titleKey)]
                if let summary = choice.summary { exported["summary"] = text(summary, choice.summaryKey) }
                return exported
            }
        }
        switch descriptor.kind {
        case .toggle: row["kind"] = "toggle"
        case .choice(let list):
            row["kind"] = "choice"
            row["choices"] = choices(list)
        case .choiceOrNumber(let list, let number):
            row["kind"] = "choice_or_number"
            row["choices"] = choices(list)
            row["range"] = range(number)
        case .choiceOrURL(let list, let urlKey):
            row["kind"] = "choice_or_url"
            row["choices"] = choices(list)
            row["url_key"] = urlKey
        case .number(let number):
            row["kind"] = "number"
            row["range"] = range(number)
        case .color: row["kind"] = "color"
        case .sound: row["kind"] = "sound"
        case .url: row["kind"] = "url"
        case .hostList: row["kind"] = "host_list"
        case .folderList: row["kind"] = "folder_list"
        case .timeRange: row["kind"] = "time_range"
        case .theme: row["kind"] = "theme"
        case .fontFamily: row["kind"] = "font_family"
        case .text: row["kind"] = "text"
        case .numberList(let number):
            row["kind"] = "number_list"
            row["range"] = range(number)
        case .stringMap: row["kind"] = "string_map"
        case .soundRules: row["kind"] = "sound_rules"
        case .stringList: row["kind"] = "string_list"
        case .orderedChoices(let list):
            row["kind"] = "string_list"
            row["choices"] = choices(list)
            row["ordered"] = true
        case .choiceSet(let list):
            row["kind"] = "string_list"
            row["choices"] = choices(list)
            row["ordered"] = false
        case .json(let shape):
            row["kind"] = "json"
            row["shape"] = foundation(shape)
        }
        // How another validator checks the value: portable, or a domain only the app knows (theme
        // names, installed fonts, system sounds) or with its own shape (row-facts.json).
        row["validation"] = SettingsSchema.validationByKey[descriptor.id]
            ?? (row["kind"] as? String).flatMap { SettingsSchema.validationByKind[$0] } ?? SettingsSchema.defaultValidation
        // An app id row carries the manifest's id pattern, so the web page checks the same rule.
        if row["validation"] as? String == "domain:app_id" { row["pattern"] = SettingsSchema.appIDPattern }
        let samples = SettingsSchemaSamples.samples(row: row)
        row["accepts"] = samples.accept.filter(descriptor.accepts).map(foundation)
        row["refuses"] = samples.refuse.filter { !descriptor.accepts($0) }.map(foundation)
        return row
    }

    nonisolated func range(_ number: SettingNumber) -> [String: Any] {
        let unit: String = switch number.unit {
        case .points: "points"
        case .milliseconds: "milliseconds"
        case .seconds: "seconds"
        case .minutes: "minutes"
        case .days: "days"
        case .count: "count"
        case .fraction: "fraction"
        }
        return ["min": number.range.lowerBound, "max": number.range.upperBound, "step": number.step,
                "unit": unit, "placeholder": number.placeholder]
    }

    /// `JSONValue` as a Foundation JSON object.
    nonisolated func foundation(_ value: JSONValue) -> Any {
        switch value {
        case .null: NSNull()
        case .bool(let bool): bool
        case .number(let number): number
        case .string(let string): string
        case .array(let items): items.map(foundation)
        case .object(let members): members.mapValues(foundation)
        }
    }
}
