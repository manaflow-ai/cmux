import Foundation

/// Private per-account connection health snapshot returned by
/// `GET /v1/me/connectivity/{summary,series,events}` for Settings → Connection Health.
public struct SettingsConnectivityHealth: Equatable, Sendable {
    public struct Totals: Equatable, Sendable {
        public var samples: Int
        public var dialOk: Int
        public var dialFail: Int
        public var connectSuccessRate: Double?
        public var linkDrops: Int
        public var shortLivedDrops: Int
        public var roams: Int
        public var probeTimeouts: Int
        public var standbyPromotes: Int
        public var signalingDrops: Int
        public var silentReaps: Int
        public var macReplaces: Int
        public var acpmuxRecovers: Int
        public var pathSwitches: Int
        public var setupP50Ms: Int?
        public var setupP95Ms: Int?
        public var rttP50Ms: Int?
        public var rttP95Ms: Int?
        public var avgLossPct: Double?
        public var pathMix: [String: Int]

        public init(samples: Int = 0, dialOk: Int = 0, dialFail: Int = 0, connectSuccessRate: Double? = nil,
                    linkDrops: Int = 0, shortLivedDrops: Int = 0, roams: Int = 0, probeTimeouts: Int = 0,
                    standbyPromotes: Int = 0, signalingDrops: Int = 0, silentReaps: Int = 0, macReplaces: Int = 0,
                    acpmuxRecovers: Int = 0, pathSwitches: Int = 0, setupP50Ms: Int? = nil, setupP95Ms: Int? = nil,
                    rttP50Ms: Int? = nil, rttP95Ms: Int? = nil, avgLossPct: Double? = nil, pathMix: [String: Int] = [:]) {
            self.samples = samples
            self.dialOk = dialOk
            self.dialFail = dialFail
            self.connectSuccessRate = connectSuccessRate
            self.linkDrops = linkDrops
            self.shortLivedDrops = shortLivedDrops
            self.roams = roams
            self.probeTimeouts = probeTimeouts
            self.standbyPromotes = standbyPromotes
            self.signalingDrops = signalingDrops
            self.silentReaps = silentReaps
            self.macReplaces = macReplaces
            self.acpmuxRecovers = acpmuxRecovers
            self.pathSwitches = pathSwitches
            self.setupP50Ms = setupP50Ms
            self.setupP95Ms = setupP95Ms
            self.rttP50Ms = rttP50Ms
            self.rttP95Ms = rttP95Ms
            self.avgLossPct = avgLossPct
            self.pathMix = pathMix
        }
    }

    public struct MacHealth: Equatable, Sendable, Identifiable {
        public var id: String { deviceId }
        public var deviceId: String
        public var name: String
        public var online: Bool
        public var samples: Int
        public var drops: Int
        public var shortLivedDrops: Int
        public var rttP50Ms: Int?
        public var lastPath: String?

        public init(deviceId: String, name: String, online: Bool, samples: Int, drops: Int,
                    shortLivedDrops: Int, rttP50Ms: Int?, lastPath: String?) {
            self.deviceId = deviceId
            self.name = name
            self.online = online
            self.samples = samples
            self.drops = drops
            self.shortLivedDrops = shortLivedDrops
            self.rttP50Ms = rttP50Ms
            self.lastPath = lastPath
        }
    }

    public struct Bucket: Equatable, Sendable, Identifiable {
        public var id: Int64 { ts }
        public var ts: Int64
        public var rttP50Ms: Int?
        public var rttP95Ms: Int?
        public var direct: Int
        public var turn: Int
        public var turnTls: Int
        public var httpsRelay: Int
        public var drops: Int
        public var shortLivedDrops: Int
        public var roams: Int

        public init(ts: Int64, rttP50Ms: Int?, rttP95Ms: Int?, direct: Int, turn: Int, turnTls: Int,
                    httpsRelay: Int, drops: Int, shortLivedDrops: Int, roams: Int) {
            self.ts = ts
            self.rttP50Ms = rttP50Ms
            self.rttP95Ms = rttP95Ms
            self.direct = direct
            self.turn = turn
            self.turnTls = turnTls
            self.httpsRelay = httpsRelay
            self.drops = drops
            self.shortLivedDrops = shortLivedDrops
            self.roams = roams
        }
    }

    public struct EventItem: Equatable, Sendable, Identifiable {
        public var id: Int64
        public var ts: Int64
        public var source: String
        public var kind: String
        public var macDeviceId: String?
        public var transport: String?
        public var path: String?
        public var setupMs: Int?
        public var rttMs: Int?
        public var durationMs: Int?
        public var detail: String?

        public init(id: Int64, ts: Int64, source: String, kind: String, macDeviceId: String?,
                    transport: String?, path: String?, setupMs: Int?, rttMs: Int?, durationMs: Int?, detail: String?) {
            self.id = id
            self.ts = ts
            self.source = source
            self.kind = kind
            self.macDeviceId = macDeviceId
            self.transport = transport
            self.path = path
            self.setupMs = setupMs
            self.rttMs = rttMs
            self.durationMs = durationMs
            self.detail = detail
        }
    }

    public var window: String
    public var totals: Totals
    public var macs: [MacHealth]
    public var buckets: [Bucket]
    public var events: [EventItem]

    public init(window: String, totals: Totals, macs: [MacHealth], buckets: [Bucket], events: [EventItem]) {
        self.window = window
        self.totals = totals
        self.macs = macs
        self.buckets = buckets
        self.events = events
    }

    public var hasData: Bool {
        totals.samples > 0 || !events.isEmpty || !macs.isEmpty
    }
}
