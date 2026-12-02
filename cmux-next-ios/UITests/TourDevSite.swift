import Foundation
import Network

/// The page the intro's browser screenshot shows (`OnboardingTourShotsUITests`): a made-up toy
/// app's site, "Pocket Planets", colorful in light and dark (Aziz 2026-12-01: "something more
/// colorful and fun" than the pricing page it replaced). The test serves it on the simulator's
/// loopback for the length of the capture, on a free port it hands the app, so the screenshot
/// needs no server outside the test (a fleet host has none) and shows no real product or mark.
final class TourDevSite: Sendable {
    let port: UInt16
    private let listener: NWListener

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    /// The page's address for the app (`CMUX_MOBILE_DEMO_BROWSER_URL`).
    var address: String { "http://localhost:\(port)" }

    /// Serves the page on a free loopback port until `stop()`.
    static func start() async throws -> TourDevSite {
        let parameters = NWParameters.tcp
        // Loopback only: nothing off this Mac can reach it.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let response = Self.response
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global(qos: .userInitiated))
            // Any request gets the page, then the connection closes (`Connection: close`).
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { _, _, _, _ in
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let failure: NWError? = await withCheckedContinuation { continuation in
            let once = TourDevSiteOnce()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.take() { continuation.resume(returning: nil) }
                // Waiting: the listener can't bind and would wait for a network change; a loopback
                // listener never gets one, so it fails the test with the reason instead of hanging.
                case .failed(let error), .waiting(let error): if once.take() { continuation.resume(returning: error) }
                case .cancelled: if once.take() { continuation.resume(returning: .posix(.ECANCELED)) }
                default: break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
        if let failure {
            listener.cancel()
            throw failure
        }
        guard let port = listener.port?.rawValue, port != 0 else {
            listener.cancel()
            throw NWError.posix(.EADDRNOTAVAIL)
        }
        return TourDevSite(listener: listener, port: port)
    }

    func stop() {
        listener.cancel()
    }

    /// The whole HTTP response: headers, then the page.
    private static let response: Data = {
        let body = Data(html.utf8)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }()

    private static let html = #"""
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <meta name="color-scheme" content="light dark">
    <title>Pocket Planets</title>
    <style>
      :root {
        --bg: #fff7ec;
        --ink: #2a1b3d;
        --ink2: #6b5a80;
        --card: #ffffff;
        --line: rgba(42, 27, 61, 0.08);
        --sky1: #ffd6e8;
        --sky2: #ffe9c7;
        --sky3: #c9f2ff;
        --pop: #ff4f9a;
        --pop2: #ff9a3c;
        --mint: #3ddc97;
        --star: #ffbf3c;
      }
      @media (prefers-color-scheme: dark) {
        :root {
          --bg: #120a24;
          --ink: #fff4fb;
          --ink2: #c3b4dd;
          --card: #1e1338;
          --line: rgba(255, 255, 255, 0.09);
          --sky1: #3a1466;
          --sky2: #1b0f3d;
          --sky3: #0d2a4a;
          --pop: #ff5fa8;
          --pop2: #ffa94d;
          --mint: #4ff0aa;
          --star: #ffd25e;
        }
      }
      * { box-sizing: border-box; margin: 0; padding: 0; }
      html, body { background: var(--bg); color: var(--ink); }
      body {
        font-family: ui-rounded, "SF Pro Rounded", -apple-system, system-ui, sans-serif;
        -webkit-font-smoothing: antialiased;
        overflow-x: hidden;
      }
      header {
        display: flex; align-items: center; justify-content: space-between;
        padding: 14px 20px 12px;
      }
      .logo { display: flex; align-items: center; gap: 9px; font-weight: 800; font-size: 19px; letter-spacing: -0.2px; }
      .logo i {
        width: 28px; height: 28px; border-radius: 50%; display: block; position: relative;
        background: radial-gradient(circle at 32% 30%, #ffe27a, #ff8a3d 55%, #e2457a);
      }
      .logo i::after {
        content: ""; position: absolute; left: -6px; right: -6px; top: 11px; height: 6px;
        border: 2px solid var(--pop); border-radius: 50%; transform: rotate(-16deg);
      }
      .pill {
        font-size: 13px; font-weight: 700; padding: 7px 12px; border-radius: 999px;
        background: var(--ink); color: var(--bg);
      }
      .hero {
        position: relative; margin: 4px 14px 0; padding: 26px 22px 30px; border-radius: 30px; overflow: hidden;
        background: linear-gradient(160deg, var(--sky1), var(--sky2) 55%, var(--sky3));
      }
      .badge {
        display: inline-flex; align-items: center; gap: 6px; font-size: 13px; font-weight: 700;
        padding: 6px 11px; border-radius: 999px; background: rgba(255,255,255,0.7); color: #7a2a63;
      }
      @media (prefers-color-scheme: dark) { .badge { background: rgba(255,255,255,0.12); color: #ffc6e4; } }
      h1 { font-size: 40px; line-height: 1.02; letter-spacing: -1.2px; font-weight: 900; margin-top: 14px; max-width: 250px; }
      h1 span {
        background: linear-gradient(90deg, var(--pop), var(--pop2));
        -webkit-background-clip: text; background-clip: text; color: transparent;
      }
      .lede { font-size: 16px; line-height: 1.4; color: var(--ink2); margin-top: 12px; max-width: 220px; }
      .cta {
        display: inline-block; margin-top: 20px; padding: 14px 22px; border-radius: 999px; font-weight: 800; font-size: 16px;
        color: #fff; background: linear-gradient(90deg, var(--pop), var(--pop2));
        box-shadow: 0 10px 24px -8px rgba(255, 79, 154, 0.7);
      }
      .planet { position: absolute; border-radius: 50%; }
      .p1 { width: 132px; height: 132px; right: -26px; top: 60px;
            background: radial-gradient(circle at 30% 28%, #ffe69a, #ff9a3c 45%, #ff4f9a 80%); box-shadow: inset -14px -10px 0 rgba(0,0,0,0.08); }
      .ring { position: absolute; right: -52px; top: 112px; width: 190px; height: 34px; border-radius: 50%;
              border: 5px solid rgba(124, 77, 255, 0.75); transform: rotate(-18deg); }
      .p2 { width: 46px; height: 46px; right: 88px; top: 210px;
            background: radial-gradient(circle at 30% 30%, #b8fff0, #3ddc97 60%, #1aa874); }
      .p3 { width: 22px; height: 22px; right: 40px; top: 30px;
            background: radial-gradient(circle at 30% 30%, #d7c8ff, #7c4dff); }
      .spark { position: absolute; color: var(--star); font-size: 16px; }
      .s1 { right: 132px; top: 40px; } .s2 { right: 20px; top: 228px; font-size: 12px; } .s3 { right: 150px; top: 150px; font-size: 11px; }
      .chips { display: flex; gap: 8px; padding: 18px 16px 4px; overflow: hidden; }
      .chip { flex: none; display: flex; align-items: center; gap: 6px; padding: 9px 13px; border-radius: 999px;
              background: var(--card); border: 1px solid var(--line); font-size: 14px; font-weight: 700; }
      h2 { font-size: 21px; font-weight: 900; letter-spacing: -0.4px; padding: 20px 20px 10px; }
      .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 12px; padding: 0 16px 120px; }
      .card { border-radius: 22px; padding: 14px; background: var(--card); border: 1px solid var(--line); }
      .orb { height: 92px; border-radius: 16px; position: relative; overflow: hidden; }
      .orb b { position: absolute; left: 50%; top: 50%; width: 58px; height: 58px; margin: -29px 0 0 -29px; border-radius: 50%; }
      .o1 { background: linear-gradient(135deg, #7c4dff, #c86bff); } .o1 b { background: radial-gradient(circle at 30% 30%, #fff1a8, #ffbf3c 60%, #ff7a3c); }
      .o2 { background: linear-gradient(135deg, #1fc8db, #3ddc97); } .o2 b { background: radial-gradient(circle at 30% 30%, #ffd1ea, #ff4f9a 65%, #c2185b); }
      .o3 { background: linear-gradient(135deg, #ff9a3c, #ff4f9a); } .o3 b { background: radial-gradient(circle at 30% 30%, #d6f6ff, #4fb6ff 60%, #2a5bd7); }
      .o4 { background: linear-gradient(135deg, #2a1b6b, #5b3cc4); } .o4 b { background: radial-gradient(circle at 30% 30%, #c9ffe9, #3ddc97 60%, #138a5e); }
      .card h3 { font-size: 15px; font-weight: 800; margin-top: 10px; }
      .card p { font-size: 13px; color: var(--ink2); margin-top: 2px; }
    </style>
    </head>
    <body>
      <header>
        <div class="logo"><i></i>Pocket Planets</div>
        <div class="pill">v0.3 beta</div>
      </header>
      <section class="hero">
        <div class="planet p1"></div><div class="ring"></div>
        <div class="planet p2"></div><div class="planet p3"></div>
        <div class="spark s1">✦</div><div class="spark s2">✦</div><div class="spark s3">✦</div>
        <div class="badge">🚀 New: ring builder</div>
        <h1>Build a tiny <span>world</span>.</h1>
        <p class="lede">Pick a sun, drop in oceans, add a moon or three.</p>
        <a class="cta">Start building</a>
      </section>
      <div class="chips">
        <div class="chip">🌋 Volcanoes</div><div class="chip">🌊 Oceans</div><div class="chip">🌙 Moons</div><div class="chip">☄️ Comets</div>
      </div>
      <h2>Fresh from the galaxy</h2>
      <div class="grid">
        <div class="card"><div class="orb o1"><b></b></div><h3>Sunny Side</h3><p>2 moons · warm</p></div>
        <div class="card"><div class="orb o2"><b></b></div><h3>Bubblegum</h3><p>pink seas</p></div>
        <div class="card"><div class="orb o3"><b></b></div><h3>Blue Marble</h3><p>calm · cloudy</p></div>
        <div class="card"><div class="orb o4"><b></b></div><h3>Mossy Rock</h3><p>forests</p></div>
      </div>
    </body>
    </html>
    """#
}

/// True the first time only (a listener reports several states; one resumes the wait).
private final class TourDevSiteOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.withLock {
            defer { taken = true }
            return !taken
        }
    }
}
