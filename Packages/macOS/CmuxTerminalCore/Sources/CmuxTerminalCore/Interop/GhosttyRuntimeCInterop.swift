public import Darwin
public import Foundation
public import GhosttyKit

// lint:allow free-function — @_silgen_name FFI declaration: the symbol is
// exported by libghostty without a public header entry, so it must be declared
// as a bare function signature for the linker to bind.
@_silgen_name("ghostty_surface_clear_selection")
private func cmux_ghostty_surface_clear_selection(_ surface: ghostty_surface_t) -> Bool

/// The one sanctioned seam for libghostty symbols that are linked by name
/// rather than imported through the GhosttyKit header.
///
/// cmux's libghostty fork exports a small number of symbols that are not part
/// of the public `ghostty.h` surface. Each one is declared privately in this
/// file with `@_silgen_name` and exposed as a static member here, so every
/// header-less FFI binding in the codebase lives behind a single type instead
/// of being scattered as bare function declarations.
// lint:allow namespace-type — sanctioned FFI seam: a holder for header-less
// @_silgen_name libghostty bindings; there is nothing to instantiate.
public struct GhosttyRuntimeCInterop {
    private static let initializationLock = NSLock()
    nonisolated(unsafe) private static var initializationResult: Int32?

    private init() {}

    /// Initializes libghostty once for the process.
    public static func initialize() -> Int32 {
        initializationLock.lock()
        defer { initializationLock.unlock() }

        if let initializationResult {
            return initializationResult
        }

        if getenv("NO_COLOR") != nil {
            unsetenv("NO_COLOR")
        }

        let result = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv)
        // ghostty_init applies the user's locale. Config parsing can now be the
        // first caller, before GhosttyApp's own re-pin, so restore the
        // CoreUI-safe numeric locale here for every caller.
        _ = setlocale(LC_NUMERIC, "C")
        initializationResult = result
        return result
    }

    /// Creates an empty libghostty configuration, initializing libghostty
    /// first.
    ///
    /// Finalizing a configuration reads libghostty's process arguments and
    /// environment to choose the default command and working directory. Before
    /// `ghostty_init` that state does not exist, so a configuration finalized
    /// then differs from an identical one finalized afterwards. Create every
    /// configuration that is finalized outside the app's own startup here.
    ///
    /// - Returns: The new configuration, or `nil` when libghostty fails to
    ///   initialize or allocate it. The caller frees it with
    ///   `ghostty_config_free`.
    public static func makeConfiguration() -> ghostty_config_t? {
        guard initialize() == GHOSTTY_SUCCESS else { return nil }
        return ghostty_config_new()
    }

    /// Clears the active selection on a runtime surface.
    ///
    /// Mirrors `ghostty_surface_clear_selection` from the cmux libghostty
    /// fork. The surface pointer must be a live `ghostty_surface_t`; passing a
    /// freed pointer is undefined behavior, exactly as with any other ghostty
    /// C call.
    ///
    /// - Parameter surface: The live runtime surface to clear.
    /// - Returns: Whether the runtime cleared a selection.
    @discardableResult
    public static func clearSelection(_ surface: ghostty_surface_t) -> Bool {
        cmux_ghostty_surface_clear_selection(surface)
    }

}
