/// Annotate Page's picker: react-grab in the page world, in cmux's blue, picking for design mode.
///
/// Design mode (`toggleBrowserDesignMode`, "Annotate Page") keeps its runtime in cmux's isolated
/// world: the comment bubble, the pins and the picks the chat gets. react-grab must run in the page
/// world to read React's internals, so it does the hover and the pick there: its toolbar is off, and
/// a cmux plugin turns each pick into a `cmux-annotate-pick` DOM event on the element, with what
/// react-grab read (component name, source file and line) in its `data-cmux-annotate` attribute. The
/// runtime takes the event as a click on the element (`setGrab`, `BrowserDesignModeRuntime.js`).
/// Escape in react-grab sends `cmux-annotate-exit`, and design mode turns off with it.
///
/// The library comes from ``ReactGrabScriptSource`` at its pinned hash, then ``recolored(_:)``
/// swaps its pink for the blue of design mode's outlines. When that fails, design mode keeps its
/// own picker.
///
/// ```swift
/// let grab = ReactGrab(scripts: ReactGrabScriptLoader())
/// let library = try await grab.library()
/// if await grab.start(tab, library: library) { /* react-grab picks */ }
/// await grab.stop(tab)
/// ```
public nonisolated struct ReactGrab: Sendable {
    private let scripts: any ReactGrabScriptSource

    /// Creates the picker.
    ///
    /// - Parameter scripts: Where the library comes from; production passes ``ReactGrabScriptLoader``.
    public init(scripts: any ReactGrabScriptSource) {
        self.scripts = scripts
    }

    /// The pinned library in cmux's blue, ready to run in a page.
    ///
    /// - Throws: The script source's error, or ``ReactGrabError/integrityMismatch`` when the
    ///   library's colours are not the ones ``recolored(_:)`` knows.
    public func library() async throws -> String {
        guard let library = Self.recolored(try await scripts.script()) else { throw ReactGrabError.integrityMismatch }
        return library
    }

    /// Runs react-grab on `tab` for design mode: loads `library` when the page does not have it yet,
    /// then registers the cmux plugin and turns react-grab on.
    ///
    /// - Returns: Whether react-grab now picks on the page.
    @MainActor
    public func start(_ tab: any BrowserTab, library: String) async -> Bool {
        if (try? await tab.evaluate(Self.startScript(waiting: false), world: .page, gesture: .agent)) == .bool(true) { return true }
        // A library that announces itself later (`react-grab:init`) starts then: that counts as started.
        let loaded = try? await tab.evaluate(library + "\n;\n" + Self.startScript(waiting: true), world: .page, gesture: .agent)
        return loaded == .bool(true) || loaded == .string("waiting")
    }

    /// Turns react-grab off on `tab` and takes the cmux plugin away; harmless when it never ran.
    @MainActor
    public func stop(_ tab: any BrowserTab) async {
        _ = try? await tab.evaluate(Self.stopScript, world: .page, gesture: .agent)
    }

    /// The colours of react-grab 0.1.29 that `library` swaps, with how often each appears: the
    /// overlay's sRGB triplet and its Display P3 twin, and the pink of the logo.
    static let recolors: [(pink: String, blue: String, count: Int)] = [
        ("\"210, 57, 192\"", "\"10, 132, 255\"", 1),
        ("\"0.84 0.19 0.78\"", "\"0.231 0.51 0.967\"", 1),
        ("#ff40e0", "#0a84ff", 2),
    ]

    /// `library` with react-grab's pink swapped for design mode's blue (rgb(10, 132, 255), as the
    /// runtime's outlines); nil when a colour is not there as often as ``recolors`` says, so a new
    /// release is never half pink.
    static func recolored(_ library: String) -> String? {
        var result = library
        for recolor in recolors {
            guard result.ranges(of: recolor.pink).count == recolor.count else { return nil }
            result = result.replacing(recolor.pink, with: recolor.blue)
        }
        return result
    }

    /// Registers the cmux plugin and turns react-grab on. While the library is not on the page it
    /// answers false, or, `waiting`, starts on the library's `react-grab:init` and answers "waiting".
    /// react-grab turns itself off on Escape, after a pick when it was turned on as a toggle, and on
    /// a page hidden for a while. Any turn-off but a pick's (1.5 s) asks the runtime to leave, which it
    /// does only right after a real Escape; react-grab turns on again 50 ms later while design mode is
    /// on, so the page never sits in design mode without a picker.
    static func startScript(waiting: Bool) -> String { startScriptBody.replacing("WAITING", with: waiting ? "true" : "false") }

    private static let startScriptBody = """
    (function () {
        function start(api) {
            if (!api || typeof api.registerPlugin !== 'function') return false;
            var state = window.__cmuxAnnotate || (window.__cmuxAnnotate = {});
            state.on = true;
            state.batch = null;
            state.pickedAt = 0;
            function common(elements) {
                var node = elements[0];
                while (node && !elements.every(function (element) { return node.contains(element); })) node = node.parentElement;
                return node || elements[0];
            }
            // The React components around `element`, nearest first, and the dev build's source hint,
            // from React's fiber on the element (react-grab's own reader needs React to load after it).
            function fiberContext(element) {
                var node = element;
                for (var hops = 0; node && hops < 8; hops += 1, node = node.parentElement) {
                    var key = Object.keys(node).find(function (name) { return name.indexOf('__reactFiber$') === 0; });
                    if (!key) continue;
                    var names = [], source = null, fiber = node[key];
                    for (var steps = 0; fiber && names.length < 4 && steps < 64; steps += 1, fiber = fiber.return) {
                        var type = fiber.type;
                        var name = typeof type === 'function' ? (type.displayName || type.name)
                            : (type && typeof type === 'object' ? (type.displayName || (type.render && (type.render.displayName || type.render.name))) : null);
                        if (typeof name === 'string' && name.length > 1 && names.indexOf(name) < 0) names.push(name);
                        var hint = fiber._debugSource;
                        if (!source && hint && typeof hint.fileName === 'string') source = { file: hint.fileName, line: hint.lineNumber };
                    }
                    return { components: names, source: source };
                }
                return { components: [], source: null };
            }
            function send(target, context) {
                try { target.setAttribute('data-cmux-annotate', JSON.stringify(context)); } catch (_) {}
                target.dispatchEvent(new CustomEvent('cmux-annotate-pick', { bubbles: true, composed: true }));
            }
            function flush() {
                var elements = state.batch || [];
                state.batch = null;
                if (!elements.length || !state.on) return;
                var target = elements.length === 1 ? elements[0] : common(elements);
                var fiber = { components: [], source: null };
                try { fiber = fiberContext(target); } catch (_) {}
                var context = { components: fiber.components, file: fiber.source && fiber.source.file, line: fiber.source && fiber.source.line };
                function named(name) {
                    if (typeof name === 'string' && name && context.components.indexOf(name) < 0) context.components.unshift(name);
                }
                try { named(api.getDisplayName(target)); } catch (_) {}
                var done = false;
                function finish(source) {
                    if (done) return;
                    done = true;
                    if (source && typeof source === 'object') {
                        named(source.componentName);
                        if (source.filePath) { context.file = source.filePath; context.line = source.lineNumber || null; }
                    }
                    send(target, context);
                }
                setTimeout(function () { finish(null); }, 250);
                try { Promise.resolve(api.getSource(target)).then(finish, function () { finish(null); }); } catch (_) { finish(null); }
            }
            try { api.setEnabled(true); } catch (_) {}
            try { api.unregisterPlugin('cmux-annotate'); } catch (_) {}
            api.registerPlugin({
                name: 'cmux-annotate',
                theme: { toolbar: { enabled: false } },
                options: { activationMode: 'toggle', freezeReactUpdates: false },
                hooks: {
                    onElementSelect: function (element) {
                        state.pickedAt = Date.now();
                        if (!state.batch) {
                            state.batch = [];
                            setTimeout(flush, 0);
                        }
                        state.batch.push(element);
                        return true;
                    },
                    onDeactivate: function () {
                        if (!state.on) return;
                        if (Date.now() - state.pickedAt >= 1500) document.dispatchEvent(new CustomEvent('cmux-annotate-exit'));
                        setTimeout(function () { if (state.on && !api.isActive()) api.activate(); }, 50);
                    }
                }
            });
            api.activate();
            return true;
        }
        var api = window.__REACT_GRAB__;
        if (api) return start(api);
        if (!WAITING) return false;
        window.addEventListener('react-grab:init', function (event) { start(event.detail); }, { once: true });
        return 'waiting';
    })();
    """

    /// Turns react-grab off and takes the cmux plugin away, so the page's own shortcut for it does nothing.
    static let stopScript = """
    (function () {
        var state = window.__cmuxAnnotate;
        if (state) { state.on = false; state.batch = null; }
        var api = window.__REACT_GRAB__;
        if (!api) return false;
        try { api.deactivate(); } catch (_) {}
        try { api.unregisterPlugin('cmux-annotate'); } catch (_) {}
        try { api.setEnabled(false); } catch (_) {}
        return true;
    })();
    """
}
