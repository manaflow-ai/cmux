package dev.cmux.android

// The transport report from CmuxMobileArtifacts/MockArtifactSource.swift.
internal const val feedTransportReport = """<!doctype html>
<html><head><meta name="viewport" content="width=device-width, initial-scale=1">
<style>
  :root { color-scheme: light dark; }
  body { font: -apple-system-body; margin: 24px; }
  h1 { font-size: 26px; margin-bottom: 4px; }
  .sub { color: gray; margin-top: 0; }
  .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 12px; margin: 20px 0; }
  .card { border-radius: 14px; padding: 14px; background: rgba(127,127,127,.12); }
  .num { font-size: 30px; font-weight: 700; }
  .ok { color: #2fbf71; }
  table { width: 100%; border-collapse: collapse; }
  td, th { text-align: left; padding: 8px 4px; border-bottom: 0.5px solid rgba(127,127,127,.4); }
</style></head>
<body>
  <h1>Transport switch</h1>
  <p class="sub">Test report · cmux-mobile-link</p>
  <div class="grid">
    <div class="card"><div class="num ok">45</div>tests passed</div>
    <div class="card"><div class="num">0</div>failures</div>
    <div class="card"><div class="num">38 ms</div>WireGuard RTT</div>
    <div class="card"><div class="num">52 ms</div>WebRTC RTT</div>
  </div>
  <table>
    <tr><th>Suite</th><th>Result</th></tr>
    <tr><td>LinkDialerTests</td><td class="ok">14 passed</td></tr>
    <tr><td>cmux-mobile-link</td><td class="ok">31 passed</td></tr>
  </table>
</body></html>"""

internal fun feedDemoDiff(report: Boolean): List<FeedDiffFile> {
    if (report) {
        val lines = feedTransportReport.lines().mapIndexed { index, line ->
            FeedDiffLine('+', line, null, index + 1)
        }
        return listOf(FeedDiffFile("cmux-next-ios/verify/transport-report.html", 'A', lines))
    }
    return listOf(
        FeedDiffFile(
            "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTransport/LinkDialer.swift",
            'M', demoRows(dialerPatch),
        ),
        FeedDiffFile(
            "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTransport/TransportKind.swift",
            'A', demoRows(kindPatch),
        ),
        FeedDiffFile(
            "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileSettings/ConnectionSettings.swift",
            'M', demoRows(settingsPatch),
        ),
    )
}

// Precomputed from CmuxMobileAgentChat/MockScript.swift with the tour's
// Built-in cellular selection. A pipe preserves empty context lines.
private fun demoRows(patch: String): List<FeedDiffLine> {
    var old = 1
    var new = 1
    return patch.lines().map {
        val marker = if (it.first() == '|') ' ' else it.first()
        FeedDiffLine(marker, it.drop(1), if (marker == '+') null else old++, if (marker == '-') null else new++)
    }
}

private const val dialerPatch = """|import Foundation
|
-/// Opens the framed link to a Mac.
+/// Opens the framed link to a Mac over the selected transport.
|public struct LinkDialer: Sendable {
|    let signaling: SignalingClient
|    let iceProvider: ICEProvider
+    let transport: @Sendable () -> TransportKind
|
-    public init(signaling: SignalingClient, iceProvider: ICEProvider) {
+    public init(signaling: SignalingClient, iceProvider: ICEProvider, transport: @escaping @Sendable () -> TransportKind) {
|        self.signaling = signaling
|        self.iceProvider = iceProvider
+        self.transport = transport
|    }
|
|    public func dial(_ mac: MacDevice) async throws -> MacLink {
-        let servers = try await iceProvider.servers()
|        let session = UUID()
-        let channel = try await WebRTCDialer(servers: servers)
-            .connect(to: mac.id, session: session, signaling: signaling)
-        return MacLink(stream: channel)
+        switch transport() {
+        case .webrtc:
+            let servers = try await iceProvider.servers()
+            let channel = try await WebRTCDialer(servers: servers)
+                .connect(to: mac.id, session: session, signaling: signaling)
+            return MacLink(stream: channel, kind: .webrtc)
+        case .wireguard:
+            let tunnel = try await WireGuardDialer(signaling: signaling)
+                .connect(to: mac.id, session: session)
+            return MacLink(stream: try await tunnel.openStream(port: 7420), kind: .wireguard)
+        }
|    }
|
|    public func redial(_ link: MacLink, to mac: MacDevice) async throws -> MacLink {
|        await link.close(reason: "redial")
|        return try await dial(mac)
|    }
|
|    func log(_ message: String) {
|        Logger.link.debug("\(message)")
|    }
|}"""

private const val kindPatch = """+import Foundation
+
+/// How the phone reaches a Mac. Both produce the same framed `Link`.
+public enum TransportKind: String, CaseIterable, Codable, Sendable {
+    /// Data channel `cmux-mobile-link`, TURN when no direct path exists.
+    case webrtc
+    /// One smoltcp TCP stream to the Mac's overlay address.
+    case wireguard
+
+    public var displayName: String {
+        switch self {
+        case .webrtc: "WebRTC"
+        case .wireguard: "WireGuard"
+        }
+    }
+}"""

private const val settingsPatch = """|import SwiftUI
|
|struct ConnectionSettings: View {
+    @AppStorage("transport") private var transport: TransportKind = .wireguard
+
|    var body: some View {
|        Section("Connection") {
-            Picker(selection: .constant(0)) {
-                Text("WebRTC").tag(0)
-                Text("WireGuard").tag(1)
+            Picker(selection: ${'$'}transport) {
+                ForEach(TransportKind.allCases, id: \.self) { kind in
+                    Text(kind.displayName).tag(kind)
+                }
|            } label: {
|                Label("Transport", systemImage: "point.3.connected.trianglepath.dotted")
|            }
|        }
|    }
|}"""
