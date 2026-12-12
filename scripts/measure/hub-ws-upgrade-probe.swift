// The device hub's WebSocket upgrade from this Mac, plain and shaped like the cmux app's socket, each unauthenticated
// (so each should get the hub's 401 at once). Run 46730551317: on a Blacksmith macOS VM the app's own upgrade finished
// TLS in 40 ms and then heard nothing for 15 s, every attempt, while a plain URLSessionWebSocketTask there got its
// 401 in 0.08 s (run 46753563267). The app's socket differs in a URLProtocol subclass first in protocolClasses
// (CmuxEgress.session) and the X-Cmux-Build-Space and bearer headers; a 15 s silence in one variant names the cause.
// No secret: no token is sent or read.
//   xcrun swift scripts/measure/hub-ws-upgrade-probe.swift [HOST]   (default cmux-device-hub-dev.debussy.workers.dev)
//   cmux-ci run --class light --script scripts/measure/hub-ws-upgrade-probe.sh --ref SHA
import Foundation
// The app's socket session (CmuxEgress.session) puts a URLProtocol subclass first in protocolClasses that
// declines listed hosts; the app's upgrade also carries X-Cmux-Build-Space and a bearer. Each variant here
// adds one of those, unauthenticated, so a 15 s silence names the one that stalls the upgrade.
final class PassThrough: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { false }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}
final class Metrics: NSObject, URLSessionTaskDelegate {
    func urlSession(_ s: URLSession, task: URLSessionTask, didFinishCollecting m: URLSessionTaskMetrics) {
        for t in m.transactionMetrics {
            print("  metrics: protocol=\(t.networkProtocolName ?? "-") reused=\(t.isReusedConnection) proxy=\(t.isProxyConnection) remote=\(t.remoteAddress ?? "-")")
        }
    }
}
let host = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "cmux-device-hub-dev.debussy.workers.dev"
func probe(_ label: String, gated: Bool, headers: [String: String]) {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.httpCookieStorage = nil
    config.timeoutIntervalForRequest = 120
    if gated { config.protocolClasses = [PassThrough.self] + (config.protocolClasses ?? []) }
    let session = URLSession(configuration: config, delegate: Metrics(), delegateQueue: nil)
    var request = URLRequest(url: URL(string: "wss://\(host)/v1/user/ws")!)
    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
    let task = session.webSocketTask(with: request)
    task.maximumMessageSize = 1 << 20
    let start = Date()
    let done = DispatchSemaphore(value: 0)
    task.resume()
    task.sendPing { error in
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? -1
        print(String(format: "%@: ping answered after %.3f s: status=%d error=%@", label, Date().timeIntervalSince(start), status,
                     error.map { ($0 as NSError).code.description } ?? "none"))
        done.signal()
    }
    if done.wait(timeout: .now() + 15) == .timedOut {
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? -1
        print("\(label): ping NOT answered in 15 s: status=\(status) state=\(task.state.rawValue)")
        task.cancel(with: .goingAway, reason: nil)
    }
    Thread.sleep(forTimeInterval: 0.5)
    session.invalidateAndCancel()
}
let space = ["X-Cmux-Build-Space": "dev:rct-probe"]
let bearer = ["Authorization": "Bearer probe-not-a-token"]
probe("plain", gated: false, headers: [:])
probe("gated", gated: true, headers: [:])
probe("space+bearer", gated: false, headers: space.merging(bearer) { a, _ in a })
probe("gated+space+bearer", gated: true, headers: space.merging(bearer) { a, _ in a })
