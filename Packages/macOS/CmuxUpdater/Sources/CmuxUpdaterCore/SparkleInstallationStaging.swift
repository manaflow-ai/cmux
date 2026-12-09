public import Foundation

/// Removes app copies Sparkle left in its `Installation` staging directory.
///
/// Sparkle unpacks each update into `Installation/<id>/` and only deletes that folder when the
/// install finishes. A killed or interrupted install (quit during extraction, a crash, a reboot)
/// leaves the half-written `*.app` behind, often without an `Info.plist`. macOS then flags those
/// copies as "damaged app" on unattended screens. Nothing in Sparkle revisits the folder later, so
/// the host sweeps it on launch.
public struct SparkleInstallationStaging {
    /// Whether an app bundle is complete and carries a valid code signature.
    public typealias SignatureCheck = (URL) -> Bool

    private let fileManager: FileManager
    private let isValidlySigned: SignatureCheck

    /// Creates a sweeper. `isValidlySigned` decides if a staged bundle is intact; the default
    /// accepts only bundles that have an `Info.plist` (the host app supplies a real signature check).
    public init(
        fileManager: FileManager = .default,
        isValidlySigned: @escaping SignatureCheck = SparkleInstallationStaging.hasInfoPlist
    ) {
        self.fileManager = fileManager
        self.isValidlySigned = isValidlySigned
    }

    /// True when the bundle has `Contents/Info.plist`.
    public static func hasInfoPlist(_ appURL: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: appURL.appendingPathComponent("Contents/Info.plist").path
        )
    }

    /// Deletes staged `*.app` copies older than the running install that are not validly signed,
    /// then any staging folder left with no app in it. Returns the removed paths.
    ///
    /// A copy newer than the running install may belong to an install in flight and is kept, as is
    /// any validly signed copy.
    @discardableResult
    public func removeStale(installationURL: URL, currentInstallURL: URL) -> [URL] {
        guard let currentDate = modificationDate(currentInstallURL),
              let entries = try? fileManager.contentsOfDirectory(
                at: installationURL, includingPropertiesForKeys: nil
              ) else { return [] }
        var removed: [URL] = []
        for entry in entries {
            if entry.pathExtension == "app" {
                if remove(app: entry, olderThan: currentDate) { removed.append(entry) }
                continue
            }
            guard let children = try? fileManager.contentsOfDirectory(
                at: entry, includingPropertiesForKeys: nil
            ) else { continue }
            for child in children where child.pathExtension == "app" {
                if remove(app: child, olderThan: currentDate) { removed.append(child) }
            }
            if (try? fileManager.contentsOfDirectory(atPath: entry.path))?.isEmpty == true,
               (try? fileManager.removeItem(at: entry)) != nil {
                removed.append(entry)
            }
        }
        return removed
    }

    private func remove(app: URL, olderThan date: Date) -> Bool {
        guard let appDate = modificationDate(app), appDate < date else { return false }
        guard !isValidlySigned(app) else { return false }
        return (try? fileManager.removeItem(at: app)) != nil
    }

    private func modificationDate(_ url: URL) -> Date? {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
