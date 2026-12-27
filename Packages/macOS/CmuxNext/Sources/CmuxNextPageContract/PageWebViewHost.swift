public import AppKit
public import Foundation

/// Host contract for a mounted React page view (`PageWebView`), letting leaf feature modules
/// hold and drive a page without depending on `CmuxNextPages`.
@MainActor
public protocol PageWebViewHost: AnyObject {
    var hostView: NSView { get }
    var onOpenExternal: ((URL) -> Void)? { get set }
    @discardableResult func send(command: String, arguments: [String: JSONValue]) -> Bool
    func open(route: String)
    func reload()
    func focusPage()
    func close()
}

public extension PageWebViewHost {
    @discardableResult func send(command: String) -> Bool {
        send(command: command, arguments: [:])
    }
}
