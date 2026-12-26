import Foundation
import os

extension MobileHostSupervisor {
    func sendAcpmux(_ child: MobileHostProcess, inputs: Inputs) async {
        guard let endpoint = await inputs.acpmux() else { return }
        child.send(MobileHostLaunch.acpmuxLine(url: endpoint.url, token: endpoint.token))
    }

    /// Starts a browser host for hostd without holding up its other requests.
    func startBrowser(_ child: MobileHostProcess, inputs: Inputs, request: UInt64, tab: String, url: String) {
        guard let hosts = inputs.browserHosts else {
            child.send(MobileHostLaunch.browserFailedLine(request: request, reason: "this build has no browser host"))
            return
        }
        let logger = logger
        // task-owner: one start per need_browser; it ends when the host listens or fails
        Task {
            do {
                let host = try await hosts.start(tab: tab, url: url) { [weak child] in
                    _ = child?.send(MobileHostLaunch.browserGoneLine(tab: tab))
                }
                logger.info("browser host for \(tab, privacy: .public) on port \(host.port, privacy: .public)")
                child.send(MobileHostLaunch.browserLine(request: request, port: host.port, secret: host.secret))
            } catch {
                logger.error("browser host for \(tab, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                child.send(MobileHostLaunch.browserFailedLine(request: request, reason: String(describing: error)))
            }
        }
    }

    /// Starts a simulator surface source for hostd without holding up its other requests.
    func startSurface(_ child: MobileHostProcess, inputs: Inputs, request: UInt64, tab: String) {
        guard let sources = inputs.surfaceHosts else {
            child.send(MobileHostLaunch.surfaceFailedLine(request: request, reason: "this build does not stream simulators"))
            return
        }
        let logger = logger
        // task-owner: one start per need_surface; it ends when the source listens or fails
        Task {
            do {
                let source = try await sources.start(tab: tab) { [weak child] in
                    _ = child?.send(MobileHostLaunch.surfaceGoneLine(tab: tab))
                }
                logger.info("surface source for \(tab, privacy: .public) on port \(source.port, privacy: .public)")
                child.send(MobileHostLaunch.surfaceLine(request: request, port: source.port, secret: source.secret))
            } catch {
                logger.error("surface source for \(tab, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                child.send(MobileHostLaunch.surfaceFailedLine(request: request, reason: String(describing: error)))
            }
        }
    }
}
