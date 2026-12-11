import Foundation

/// The avatar uploads' refusal text (`Avatars.xcstrings`).
struct AvatarStrings {
    static var uploadLimits: String {
        String(localized: "avatars.upload.limits",
               defaultValue: "Use a PNG, JPEG, WebP, HEIC or GIF up to 20 MB. A moving GIF can be at most 512 KB and 256 × 256 pixels.",
               table: "Avatars", bundle: .localizedModule)
    }

    static var uploadUnsaved: String {
        String(localized: "avatars.upload.unsaved", defaultValue: "cmux couldn’t save that picture on this Mac.", table: "Avatars", bundle: .localizedModule)
    }
}
