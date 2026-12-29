package import Foundation

/// Seam for starting an in-app HTTPS web auth sheet from `CmuxNextAccounts` without depending on `CmuxNextPopups`.
@MainActor
package protocol GitHubInstallWebAuthRequesting: AnyObject {
    func beginHTTPS(url: URL, callbackHost: String, callbackPath: String,
                    matches: @escaping @MainActor (URL) -> Bool,
                    redirect: @escaping @MainActor (URL) -> URL?,
                    complete: @escaping @MainActor (URL) -> Void,
                    cancel: @escaping @MainActor () -> Void)
}
