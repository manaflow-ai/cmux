public import Foundation

/// The Diagnostics page's words. Pass, surface, process and cache names are the report's
/// identifiers and stay as the CLI wrote them.
public nonisolated struct DiagnosticsStrings {
    public nonisolated init() {}

    public static var pageTitle: String { text("diagnostics.page.title", "Diagnostics") }
    static var build: String { text("diagnostics.section.build", "Build") }
    static var counts: String { text("diagnostics.section.counts", "Counts") }
    static var passes: String { text("diagnostics.section.passes", "Main-Thread Passes") }
    static var stalls: String { text("diagnostics.section.stalls", "Worst Stalls") }
    static var frames: String { text("diagnostics.section.frames", "Frames by Surface") }
    static var processes: String { text("diagnostics.section.processes", "Processes") }
    static var caches: String { text("diagnostics.section.caches", "Caches") }
    static var copyReport: String { text("diagnostics.button.copyReport", "Copy Report") }
    static var saveBundle: String { text("diagnostics.button.saveBundle", "Save Bundle…") }
    static var copied: String { text("diagnostics.status.copied", "Report copied.") }
    static var saved: String { text("diagnostics.status.saved", "Bundle saved.") }
    static var loading: String { text("diagnostics.status.loading", "Reading…") }
    static var none: String { text("diagnostics.status.none", "None recorded.") }
    static var noCLI: String { text("diagnostics.error.noCLI", "The bundled cmux command is missing.") }
    static var unreadable: String { text("diagnostics.error.unreadable", "cmux doctor could not run.") }
    static var name: String { text("diagnostics.column.name", "Name") }
    static var count: String { text("diagnostics.column.count", "Count") }
    static var total: String { text("diagnostics.column.total", "Total") }
    static var share: String { text("diagnostics.column.share", "Share") }
    static var duration: String { text("diagnostics.column.duration", "Duration") }
    static var verdict: String { text("diagnostics.column.verdict", "Verdict") }
    static var stack: String { text("diagnostics.column.stack", "Stack") }
    static var surface: String { text("diagnostics.column.surface", "Surface") }
    static var kind: String { text("diagnostics.column.kind", "Kind") }
    static var cpu: String { text("diagnostics.column.cpu", "CPU") }
    static var memory: String { text("diagnostics.column.memory", "Memory") }
    static var hitRate: String { text("diagnostics.column.hitRate", "Hit Rate") }
    static var hits: String { text("diagnostics.column.hits", "Hits") }
    static var misses: String { text("diagnostics.column.misses", "Misses") }
    static var wakeups: String { text("diagnostics.column.wakeups", "Wakeups") }
    static var mainThreadBusy: String { text("diagnostics.field.mainThreadBusy", "Main thread busy") }
    static var version: String { text("diagnostics.field.version", "Version") }
    static var commit: String { text("diagnostics.field.commit", "Commit") }
    static var channel: String { text("diagnostics.field.channel", "Channel") }

    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }
}
