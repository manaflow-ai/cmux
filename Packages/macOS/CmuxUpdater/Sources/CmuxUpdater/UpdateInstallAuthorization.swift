import Darwin
import Foundation

/// Whether Sparkle's installer needs an administrator's password to replace the app at a bundle.
///
/// Sparkle 2.10.0 asks for one when its `SPUSystemNeedsAuthorizationAccessForBundlePath`
/// (InstallerLauncher/SUInstallerLauncher.m) says so: the bundle or its folder is not writable, or this
/// account cannot give a new file the bundle's owner and group. Its launcher then calls
/// `AuthorizationCopyRights` with interaction allowed on the main queue as the update's extraction starts: the
/// main thread waits for the password dialog, and on a Mac nobody is at it waits for good. The app then answers
/// nothing, a logout's quit Apple event included (a fleet host, 2026-11-28: a NIGHTLY copy's main thread waited from
/// 10:07:17 to 11:01:54; loginwindow stopped the logout with "Unresponsive Application", so the macOS update it
/// was to install was not installed).
///
/// Known limit: an update a person started still asks at its extraction, which can come minutes after the
/// click. If nobody is at the Mac by then, the dialog still holds the main thread until someone answers it.
enum UpdateInstallAuthorization {
    /// True when replacing `bundle` needs a password. Sparkle's own check when its framework exports it (the same
    /// answer its installer launcher gets), else the same rule from the file system.
    static func needsPassword(bundle: URL) -> Bool {
        if let sparkle = sparkleCheck { return sparkle(bundle.path as NSString).boolValue }
        return ruleNeedsPassword(bundle: bundle)
    }

    /// Sparkle's rule without Sparkle: root needs no password; else the bundle and its folder must be writable and
    /// the bundle this account's. Sparkle's chown test passes whenever the owner matches (it then accepts a group it
    /// could not set), and no account but root can give a file another owner. `access` checks the real user, the
    /// effective one here (the app is not set-uid).
    static func ruleNeedsPassword(bundle: URL) -> Bool {
        let user = geteuid()
        guard user != 0 else { return false }
        let path = bundle.path
        guard access(path, W_OK) == 0, access(bundle.deletingLastPathComponent().path, W_OK) == 0 else { return true }
        var info = stat()
        guard stat(path, &info) == 0 else { return true }
        return info.st_uid != user
    }

    /// True when ``needsPassword(bundle:)`` asks Sparkle itself (the loaded Sparkle exports its check).
    static var usesSparkleCheck: Bool { sparkleCheck != nil }

    private typealias SparkleCheck = @convention(c) (NSString) -> ObjCBool

    /// `SPUSystemNeedsAuthorizationAccessForBundlePath` (exported by Sparkle.framework; private header
    /// SUInstallerLauncher+Private.h), nil when the loaded Sparkle does not export it.
    private static let sparkleCheck: SparkleCheck? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SPUSystemNeedsAuthorizationAccessForBundlePath") else { return nil }
        return unsafeBitCast(symbol, to: SparkleCheck.self)
    }()
}
