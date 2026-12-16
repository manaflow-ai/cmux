import CmuxMobileNotifications
import CryptoKit
import Foundation
#if canImport(Security)
import Security
#endif

// Widget push (PROTOCOL.md "Widget push", `widget-push-v1`): the Mac seals a slice of its
// widget data to this phone, the Worker keeps the newest one per Mac and wakes the widgets,
// and the widget extension fetches, verifies, opens and merges it before it draws.

/// One Mac's widget data, as it sealed it (the plaintext of a `SealedWidgetSlice`).
public struct WidgetPushSlice: Codable, Sendable, Equatable {
    public var v: Int
    /// The Mac's device id.
    public var mac: String
    /// The name the phone shows for it: the `mac` of every item it carries.
    public var macName: String
    public var seq: UInt64
    public var takenAt: Date
    public var workspaces: [CmuxWidgetSnapshot.Workspace]
    public var agents: [CmuxWidgetSnapshot.Agent]
    public var notifications: [CmuxWidgetSnapshot.Notification]

    public init(v: Int = 1, mac: String, macName: String, seq: UInt64, takenAt: Date,
                workspaces: [CmuxWidgetSnapshot.Workspace] = [], agents: [CmuxWidgetSnapshot.Agent] = [],
                notifications: [CmuxWidgetSnapshot.Notification] = []) {
        self.v = v
        self.mac = mac
        self.macName = macName
        self.seq = seq
        self.takenAt = takenAt
        self.workspaces = workspaces
        self.agents = agents
        self.notifications = notifications
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Decodes a slice's plaintext; nil for anything that is not a v1 slice.
    public static func decode(_ data: Data) -> WidgetPushSlice? {
        guard let slice = try? decoder.decode(WidgetPushSlice.self, from: data), slice.v == 1, !slice.mac.isEmpty,
              !slice.macName.isEmpty else { return nil }
        return slice
    }
}

/// Where the extension fetches this phone's slices: the Worker the app registered with, the
/// phone's device id, and the headers every request of the app carries (a dev build's
/// `X-Cmux-Build-Space`). No bearer: the extension authenticates with the read key only.
public struct WidgetPushEndpoint: Codable, Sendable, Equatable {
    public var base: URL
    public var device: String
    public var headers: [String: String]

    public init(base: URL, device: String, headers: [String: String] = [:]) {
        self.base = base
        self.device = device
        self.headers = headers
    }
}

/// Which slices the stored snapshot holds: the newest seq merged per Mac (device id,
/// lowercased), and when the app last wrote its own live data.
public struct WidgetPushState: Codable, Sendable, Equatable {
    public var seqs: [String: UInt64]
    public var liveAt: Date?

    public init(seqs: [String: UInt64] = [:], liveAt: Date? = nil) {
        self.seqs = seqs
        self.liveAt = liveAt
    }
}

/// The read key: 32 random bytes, sent as `Authorization: Widget <base64url>`, its SHA-256
/// (base64url) registered as `readKeyHash`.
public enum WidgetPushReadKey {
    public static let length = 32

    public static func generate() -> Data? {
        #if canImport(Security)
        var bytes = [UInt8](repeating: 0, count: length)
        guard SecRandomCopyBytes(kSecRandomDefault, length, &bytes) == errSecSuccess else { return nil }
        return Data(bytes)
        #else
        var generator = SystemRandomNumberGenerator()
        return Data((0..<length).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        #endif
    }

    public static func authorization(_ key: Data) -> String {
        "Widget " + PushSeal.base64url(key)
    }

    public static func hash(_ key: Data) -> String {
        PushSeal.base64url(Data(SHA256.hash(data: key)))
    }
}

/// Merges Mac slices into the stored snapshot. Pure: the tests drive it.
public enum WidgetPushMerge {
    /// Applies each slice newer than the one held for its Mac and taken after the app's own
    /// live data: that Mac's workspaces, agents and notifications are replaced (items whose
    /// `mac` is its `macName`), every other Mac's are kept, and so are the answers. Nil when
    /// no slice applies.
    public static func merge(_ slices: [WidgetPushSlice], into snapshot: CmuxWidgetSnapshot,
                             state: WidgetPushState) -> (snapshot: CmuxWidgetSnapshot, state: WidgetPushState)? {
        var snapshot = snapshot
        var state = state
        var applied = false
        for slice in slices.sorted(by: { $0.seq < $1.seq }) {
            let mac = slice.mac.lowercased()
            if let held = state.seqs[mac], slice.seq <= held { continue }
            if let liveAt = state.liveAt, slice.takenAt <= liveAt { continue }
            let name = slice.macName
            snapshot.workspaces.removeAll { $0.mac == name }
            snapshot.workspaces.append(contentsOf: slice.workspaces.map { var w = $0; w.mac = name; return w })
            snapshot.agents.removeAll { $0.mac == name }
            snapshot.agents.append(contentsOf: slice.agents.map { var a = $0; a.mac = name; return a })
            let incoming = slice.notifications.map { var n = $0; n.mac = name; return n }
            let incomingIDs = Set(incoming.map(\.id))
            snapshot.notifications.removeAll { $0.mac == name || incomingIDs.contains($0.id) }
            snapshot.notifications.append(contentsOf: incoming)
            snapshot.notifications.sort { $0.at > $1.at }
            if !snapshot.macs.contains(name) { snapshot.macs.append(name) }
            // The Mac sent it within the Worker's 24 hours: it is signed in and reachable.
            snapshot.connected = true
            state.seqs[mac] = slice.seq
            applied = true
        }
        return applied ? (snapshot, state) : nil
    }
}

/// The widget extension's fetch before it draws. Any failure leaves the stored snapshot.
public enum WidgetPushSync {
    /// The longest the extension waits for the Worker.
    public static let timeout: TimeInterval = 5

    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// `GET /v1/widget-snapshot/:deviceId` with the read key.
    public static func request(endpoint: WidgetPushEndpoint, key: Data) -> URLRequest {
        var request = URLRequest(url: endpoint.base.appending(path: "v1/widget-snapshot/\(endpoint.device)"))
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in endpoint.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(WidgetPushReadKey.authorization(key), forHTTPHeaderField: "Authorization")
        return request
    }

    /// An ephemeral session that gives up after `timeout`, the whole request included
    /// (`timeoutIntervalForResource`).
    public static let liveTransport: Transport = { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    /// Fetches, opens and merges; returns whether the stored snapshot changed. Signed out, no
    /// endpoint yet, or any failure: nothing changes.
    @discardableResult
    public static func refresh(store: WidgetStore, gate: PushTrustGate = .current(), transport: Transport = liveTransport) async -> Bool {
        guard gate.authorized, let trust = gate.trust, let keys = gate.keys,
              let endpoint = store.pushEndpoint(), endpoint.device.lowercased() == trust.phone.lowercased(),
              let key = store.pushReadKey(create: false) else { return false }
        let data: Data
        do {
            let (body, response) = try await transport(request(endpoint: endpoint, key: key))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
            data = body
        } catch {
            return false
        }
        return apply(response: data, trust: trust, keys: keys, store: store)
    }

    /// Opens each slice of a `GET /v1/widget-snapshot` body and merges the ones that verify.
    @discardableResult
    public static func apply(response data: Data, trust: PushTrust, keys: PushKeys, store: WidgetStore) -> Bool {
        struct Body: Decodable { var slices: [SealedWidgetSlice] }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return false }
        let opened = body.slices.compactMap { sealed -> WidgetPushSlice? in
            guard let plaintext = try? sealed.open(trust: trust, keys: keys),
                  let slice = WidgetPushSlice.decode(plaintext),
                  // The box names the Mac and seq it was sealed and signed for.
                  slice.mac.lowercased() == sealed.mac.lowercased(), slice.seq == sealed.seq else { return nil }
            return slice
        }
        guard let merged = WidgetPushMerge.merge(opened, into: store.snapshot(), state: store.pushState()) else { return false }
        store.write(merged: merged.snapshot, push: merged.state)
        return true
    }
}
