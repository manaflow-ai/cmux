import CmuxNextCompat
import Foundation

/// Dark Reader theme parameters passed to `DarkReader.enable(theme)` inside cmux's isolated script world.
public nonisolated struct DarkPagesTheme: Codable, Equatable, Sendable {
    public var mode: Int = 1
    public var brightness: Int = 100
    public var contrast: Int = 100
    public var sepia: Int = 0
    public var grayscale: Int = 0
    public var darkSchemeBackgroundColor: String = "#1c1c1c"
    public var darkSchemeTextColor: String = "#e8e6e3"
    public var scrollbarColor: String = ""
    public var selectionColor: String = "auto"
    public var styleSystemControls: Bool = false

    public init() {}

    /// Serializes the theme into a JSON object literal safe for script injection.
    public func jsonLiteral() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }
}

/// Builds the isolated-world scripts that apply or disable Dark Reader on a browser tab.
/// Script files are read once off the main actor and cached in memory.
public nonisolated struct DarkPagesScript {
    public nonisolated init() {}
    /// Tiny script that invokes an already-injected `globalThis.__cmuxDarkPages` runtime without
    /// resending the 355 KB Dark Reader engine; evaluates to `"missing"` if not yet injected.
    public static func fastApplyScript(decision: DarkPageDecision, theme: DarkPagesTheme = DarkPagesTheme()) -> String {
        switch decision {
        case .off, .own:
            return disableScript
        case .on, .auto:
            let mode = decision == .on ? "on" : "auto"
            let themeJSON = theme.jsonLiteral()
            return """
            (() => {
              return globalThis.__cmuxDarkPages ? globalThis.__cmuxDarkPages.apply("\(mode)", \(themeJSON)) : "missing";
            })()
            """
        }
    }

    /// Returns the full isolated-world script that loads the Dark Reader runtime and applies
    /// `decision` (`on` or `auto`) with `theme`. Evaluates to `"on"`, `"own"`, or `"off"`.
    public static func applyScript(decision: DarkPageDecision, theme: DarkPagesTheme = DarkPagesTheme()) async -> String {
        switch decision {
        case .off, .own:
            return disableScript
        case .on, .auto:
            let bundle = await DarkPagesScriptCache.shared.sources()
            guard !bundle.engine.isEmpty, !bundle.runtime.isEmpty else { return "\"off\"" }
            let mode = decision == .on ? "on" : "auto"
            let themeJSON = theme.jsonLiteral()
            return """
            (() => {
            \(bundle.engine)
            \(bundle.runtime)
            return globalThis.__cmuxDarkPages ? globalThis.__cmuxDarkPages.apply("\(mode)", \(themeJSON)) : "off";
            })()
            """
        }
    }

    /// Lightweight disable script that requires no bundle read when turning Dark Page off.
    public static let disableScript = """
    (() => {
      return globalThis.__cmuxDarkPages ? globalThis.__cmuxDarkPages.disable() : "off";
    })()
    """

    /// Parses the string result returned by `applyScript` or `disableScript`.
    public static func parseStatus(_ value: String?) -> DarkPageStatus {
        switch value {
        case "on", "engine": .on
        case "own": .own
        default: .off
        }
    }
}

/// Reads and caches `BrowserDarkReaderRuntime.js` and `BrowserDarkPagesRuntime.js` off the main actor.
private actor DarkPagesScriptCache {
    static let shared = DarkPagesScriptCache()

    struct Sources: Sendable {
        let engine: String
        let runtime: String
    }

    private var cached: Sources?

    func sources() -> Sources {
        if let cached { return cached }
        let engine = Bundle.module.url(forResource: "BrowserDarkReaderRuntime", withExtension: "js")
            .flatMap { try? Data(blockingContentsOf: $0) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let runtime = Bundle.module.url(forResource: "BrowserDarkPagesRuntime", withExtension: "js")
            .flatMap { try? Data(blockingContentsOf: $0) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let loaded = Sources(engine: engine, runtime: runtime)
        cached = loaded
        return loaded
    }
}
