import Foundation

/// This module's string catalog, and the artifact labels other modules share with it.
public enum ArtifactsText {
    static var bundle: Bundle { .module }

    /// An attachment the person added to the chat ("Attached" in the browser's detail line).
    public static var attached: String { String(localized: "Attached", bundle: .module) }

    /// The detail verb for a file the agent changed; the thumbnail memo keys an edited file on it.
    public static var edited: String { String(localized: "mobile.artifacts.edited", defaultValue: "Edited", bundle: .module) }
}
