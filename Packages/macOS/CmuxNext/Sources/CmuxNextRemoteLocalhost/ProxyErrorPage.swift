import Foundation

/// The `502` page a plain-HTTP localhost request gets when its tunnel does
/// not open. It names the machine, so a failure never looks like this Mac's
/// localhost. (`CONNECT` failures cannot carry a page: Chromium shows its own
/// tunnel error for them.)
struct ProxyErrorPage {
    var host: String
    var port: UInt16
    var machine: String
    var failure: LoopbackTunnelFailure

    var title: String { Strings.errorTitle(target: "\(displayHost):\(port)", machine: machine) }

    var detail: String {
        switch failure {
        case .refused: Strings.errorRefused(machine)
        case .unsupported: Strings.errorUnsupported(machine)
        case .disabled: Strings.errorDisabled(machine)
        case .portNotAllowed: Strings.errorPortNotAllowed(machine)
        case .unavailable: Strings.errorUnavailable(machine)
        case .linkDown: Strings.errorLinkDown(machine)
        case .other: Strings.errorOther(machine)
        }
    }

    private var displayHost: String { host.contains(":") ? "[\(host)]" : host }

    /// Whether the tunnel comes back by itself (a machine away, a stopped link): the page then loads
    /// itself again on a jittered back-off, so the person never has to reload it.
    var reloadsItself: Bool {
        switch failure {
        case .unavailable, .linkDown: true
        case .refused, .unsupported, .disabled, .portNotAllowed, .other: false
        }
    }

    /// The page's own reload: 2 s doubling to 60 s, with jitter, counted per tab in sessionStorage
    /// so a page that stays down backs off instead of hammering the tunnel. A count older than five
    /// minutes starts over (the last outage healed), and a hidden tab waits until it is shown again.
    static let reloadScript = """
    <script>(function(){var k="cmux-localhost-retry",n=0,now=Date.now();\
    try{var v=(sessionStorage.getItem(k)||"").split(":");if(now-(+v[1]||0)<300000)n=+v[0]||0;\
    sessionStorage.setItem(k,(n+1)+":"+now)}catch(e){}var d=Math.min(60000,2000*Math.pow(2,n));\
    function go(){if(document.hidden){document.addEventListener("visibilitychange",go,{once:true})}\
    else{location.reload()}}setTimeout(go,d/2+Math.random()*d/2)})()</script>
    """

    func response() -> Data {
        let body = """
        <!doctype html><html><head><meta charset="utf-8"><meta name="color-scheme" content="light dark">\
        <title>\(Self.escape(title))</title><style>body{font:14px -apple-system,system-ui,sans-serif;\
        max-width:36em;margin:18vh auto;padding:0 24px;color:#555}@media(prefers-color-scheme:dark)\
        {body{color:#aaa;background:#1e1e1e}}h1{font-size:18px;font-weight:600;color:inherit}\
        p.note{font-size:12px;opacity:.7}</style></head><body><h1>\(Self.escape(title))</h1>\
        <p>\(Self.escape(detail))</p><p class="note">\(Self.escape(Strings.errorFooter(machine)))</p>\
        \(reloadsItself ? Self.reloadScript : "")</body></html>
        """
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(bytes.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + bytes
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
