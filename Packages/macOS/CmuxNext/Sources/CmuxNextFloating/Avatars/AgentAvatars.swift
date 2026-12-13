public import AppKit
public import CmuxNextDesign
import CmuxNextWakeups
import ImageIO
import UniformTypeIdentifiers

/// The person's own avatar for each agent session (Leo 2026-10-26: "upload their own if they have
/// things from elsewhere for the avatars"), kept by ``AvatarUploads`` under the session's key
/// (``AvatarUploads/key(agent:)``) on this Mac only. The agent chat's ⋯
/// menu sets and removes it (Set Avatar…, Remove Avatar); its cards and its sender chip draw it in
/// place of the harness mark, as a small data URL the page asks for (`agent.avatar`).
@MainActor
public final class AgentAvatars {
    /// The side of the picture the page draws (its cards and chips draw it at 14 to 28 points).
    nonisolated static let side = 96

    private let uploads: AvatarUploads
    private let openPanel: MadeAheadOpenPanel?
    /// Each upload's small picture, by its still (each upload's still has its own name).
    private var made: [URL: String] = [:]

    public init(uploads: AvatarUploads, openPanel: MadeAheadOpenPanel?) {
        self.uploads = uploads
        self.openPanel = openPanel
    }

    /// Session `session`'s avatar as a data URL, drawn down off the main actor; nil for none. Asked
    /// before the launch listing is published, it waits for it. A picture replaced or removed during
    /// the draw-down is not answered: the newest one is.
    public func avatar(_ session: String) async -> String? {
        let key = AvatarUploads.key(agent: session)
        await uploads.ready()
        while let still = uploads.uploads[key]?.still {
            if let known = made[still] { return known }
            // task-owner: one small read and draw-down of a 512 px PNG; ends with it
            let src = await Task.detached(priority: WorkPriority.userVisible.taskPriority) { Self.dataURL(still) }.value
            guard uploads.uploads[key]?.still == still else { continue }
            if let src { made[still] = src }
            return src
        }
        return nil
    }

    /// A Chief as an agent chat draws a message it sent there (`chief.face`, manaflow-ai/cmux#27914):
    /// `name`, and its own `text` avatar, else its profile `picture` drawn down as `src`.
    public func chiefFace(name: String?, picture: URL?, text: String?) async -> [String: String] {
        var face: [String: String] = [:]
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { face["name"] = name }
        if let text, !text.isEmpty {
            face["text"] = text
        } else if let picture, let src = await self.picture(picture) {
            face["src"] = src
        }
        return face
    }

    /// Picture `file` (a Chief's profile picture) drawn down as the agent avatars are, as a
    /// data URL; nil when it cannot be read. Each still is drawn once.
    func picture(_ file: URL) async -> String? {
        if let known = made[file] { return known }
        // task-owner: one small read and draw-down of a still; ends with it
        let src = await Task.detached(priority: WorkPriority.userVisible.taskPriority) { Self.dataURL(file) }.value
        if let src { made[file] = src }
        return src
    }

    /// Set Avatar…: the open panel over `window`, then the upload. The new avatar; nil when the
    /// person cancelled, or when the picture was refused (a cmux dialog over `window` says why).
    public func choose(_ session: String, window: NSWindow?) async -> String? {
        guard let window, let panel = openPanel?.panel() else { return nil }
        panel.allowedContentTypes = AvatarUploads.types
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let file: URL? = await withCheckedContinuation { done in
            panel.beginSheetModal(for: window) { response in done.resume(returning: response == .OK ? panel.url : nil) }
        }
        guard let file else { return nil }
        do throws(AvatarUploads.Refusal) {
            try await uploads.store(from: file, for: AvatarUploads.key(agent: session))
        } catch {
            let spec = CmuxDialogSpec(title: error.message, buttons: [.ok()], identifier: "cmux.dialog.agentAvatar.refused")
            _ = await CmuxDialogCenter.shared.present(spec, in: .window(window))
            return nil
        }
        return await avatar(session)
    }

    /// Remove Avatar: the session's harness mark shows again.
    public func remove(_ session: String) {
        uploads.remove(AvatarUploads.key(agent: session))
    }

    /// The still at `file` drawn down to ``side`` as a PNG data URL (off the main actor).
    nonisolated static func dataURL(_ file: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: side]
        let png = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(png as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return "data:image/png;base64," + (png as Data).base64EncodedString()
    }
}
