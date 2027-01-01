public import Foundation
import CmuxNextBrowserCore
import CmuxNextBrowserAutomation

/// Why a provider frame could not be encoded or decoded.
public nonisolated enum ProviderCodecError: Error, Hashable, Sendable {
    case tooLarge(Int)
    case notJSON
    case missing(field: String, in: String)
}

/// The provider framing (plans/cmux-next/browser-host.md, "Provider
/// connection"): a big-endian u32 byte length, then that many bytes of UTF-8
/// JSON tagged by `t`, at most 64 MiB, in both directions.
public nonisolated struct ProviderCodec {
    public nonisolated init() {}
    public static let version: UInt32 = 1
    public static let maxFrameBytes = 64 << 20
    /// The host reads `hello` with this smaller limit (`MAX_HELLO_BYTES`).
    public static let maxHelloBytes = 1 << 20

    /// One frame with its length prefix.
    public static func encode(_ frame: ProviderFrame) throws(ProviderCodecError) -> Data {
        if let direct = encodeDirect(frame) {
            let bodyCount = direct.count - 4
            guard bodyCount <= maxFrameBytes else { throw .tooLarge(bodyCount) }
            return direct
        }
        let object = jsonObject(frame)
        guard JSONSerialization.isValidJSONObject(object),
              let body = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
            throw .notJSON
        }
        guard body.count <= maxFrameBytes else { throw .tooLarge(body.count) }
        var out = Data(capacity: body.count + 4)
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(body)
        return out
    }

    private static func encodeDirect(_ frame: ProviderFrame) -> Data? {
        var buf: [UInt8] = [0, 0, 0, 0]
        func str(_ k: String, _ v: String, first: Bool = false) {
            if !first { buf.append(0x2C) }
            buf.append(0x22); buf.append(contentsOf: k.utf8); buf.append(contentsOf: "\":\"".utf8)
            appendJSONString(v, to: &buf); buf.append(0x22)
        }
        switch frame {
        case .cdp(let target, let message):
            buf.reserveCapacity(48 + target.utf8.count + message.utf8.count + (message.utf8.count >> 3))
            buf.append(0x7B); str("t", "cdp", first: true); str("targetId", target); str("message", message); buf.append(0x7D)
        case .cdpAttach(let target), .cdpDetach(let target), .userInput(let target):
            buf.reserveCapacity(40 + target.utf8.count)
            buf.append(0x7B); str("t", frame.tag, first: true); str("targetId", target); buf.append(0x7D)
        case .leaseUser(let op, let target, let actor):
            buf.reserveCapacity(48 + op.utf8.count + (target?.utf8.count ?? 0) + (actor?.utf8.count ?? 0))
            buf.append(0x7B); str("t", "lease.user", first: true); str("op", op)
            if let target { str("targetId", target) }; if let actor { str("actor", actor) }; buf.append(0x7D)
        case .helloAck(let bundle, let sha):
            buf.reserveCapacity(64 + bundle.utf8.count + sha.utf8.count)
            buf.append(0x7B); str("t", "hello.ack", first: true); str("agent_bundle", bundle); str("agent_bundle_sha", sha); buf.append(0x7D)
        case .tabAccess(let target, let access, let override, let extensions):
            buf.reserveCapacity(96 + target.utf8.count + extensions.count * 16)
            buf.append(0x7B); str("t", "tab.access", first: true); str("targetId", target)
            buf.append(contentsOf: (access ? ",\"extension_host_access\":true" : ",\"extension_host_access\":false").utf8)
            buf.append(contentsOf: (override ? ",\"user_override\":true" : ",\"user_override\":false").utf8)
            if !extensions.isEmpty {
                buf.append(contentsOf: ",\"extensions\":[".utf8)
                for idx in 0..<extensions.count { if idx > 0 { buf.append(0x2C) }; buf.append(0x22); appendJSONString(extensions[idx], to: &buf); buf.append(0x22) }
                buf.append(0x5D)
            }
            buf.append(0x7D)
        case .lease(let target, let lease):
            buf.reserveCapacity(128 + target.utf8.count)
            buf.append(0x7B); str("t", "lease", first: true); str("targetId", target); buf.append(contentsOf: ",\"lease\":".utf8)
            if let lease {
                buf.append(0x7B); str("session", lease.session, first: true); str("actor", lease.actor)
                str("origin", lease.origin); str("label", lease.label)
                buf.append(contentsOf: ",\"since_ms\":".utf8); appendUInt64(lease.sinceMs, to: &buf)
                if let v = lease.onBehalfOf { str("on_behalf_of", v) }; if let v = lease.state { str("state", v) }
                if let v = lease.terminal { str("terminal", v) }; buf.append(0x7D)
            } else { buf.append(contentsOf: "null".utf8) }
            buf.append(0x7D)
        case .unknown(let tag):
            buf.reserveCapacity(12 + tag.utf8.count); buf.append(0x7B); str("t", tag, first: true); buf.append(0x7D)
        case .hello, .call, .result, .event, .input:
            return nil
        }
        let bodyLen = UInt32(truncatingIfNeeded: buf.count - 4)
        buf[0] = UInt8(truncatingIfNeeded: bodyLen >> 24); buf[1] = UInt8(truncatingIfNeeded: bodyLen >> 16)
        buf[2] = UInt8(truncatingIfNeeded: bodyLen >> 8); buf[3] = UInt8(truncatingIfNeeded: bodyLen)
        return Data(buf)
    }

    private static func appendJSONString(_ text: String, to out: inout [UInt8]) {
        let writeBuf: (UnsafeBufferPointer<UInt8>) -> Void = { buf in
            let count = buf.count; var runStart = 0, i = 0
            while i < count {
                let b = buf[i]
                if b >= 0x20 && b != 0x22 && b != 0x5C { i += 1; continue }
                if i > runStart { out.append(contentsOf: UnsafeBufferPointer(rebasing: buf[runStart..<i])) }
                switch b {
                case 0x22: out.append(0x5C); out.append(0x22)
                case 0x5C: out.append(0x5C); out.append(0x5C)
                case 0x08: out.append(0x5C); out.append(0x62)
                case 0x0C: out.append(0x5C); out.append(0x66)
                case 0x0A: out.append(0x5C); out.append(0x6E)
                case 0x0D: out.append(0x5C); out.append(0x72)
                case 0x09: out.append(0x5C); out.append(0x74)
                default:
                    let hi = b >> 4, lo = b & 0x0F
                    out.append(0x5C); out.append(0x75); out.append(0x30); out.append(0x30)
                    out.append(hi < 10 ? hi &+ 0x30 : hi &+ 0x57); out.append(lo < 10 ? lo &+ 0x30 : lo &+ 0x57)
                }
                i += 1; runStart = i
            }
            if runStart < count { out.append(contentsOf: UnsafeBufferPointer(rebasing: buf[runStart..<count])) }
        }
        if text.utf8.withContiguousStorageIfAvailable(writeBuf) == nil { Array(text.utf8).withUnsafeBufferPointer(writeBuf) }
    }

    private static func appendUInt64(_ value: UInt64, to out: inout [UInt8]) {
        if value == 0 { out.append(0x30); return }
        var mag = value
        let start = out.count
        while mag > 0 { let q = mag / 10; out.append(UInt8(mag - q * 10) &+ 0x30); mag = q }
        var lo = start, hi = out.count - 1
        while lo < hi { out.swapAt(lo, hi); lo += 1; hi -= 1 }
    }

    /// The frame's JSON object (no length prefix).
    public static func jsonObject(_ frame: ProviderFrame) -> [String: Any] {
        var o: [String: Any] = ["t": frame.tag]
        switch frame {
        case .hello(let version, let providerID, let installID, let secret, let engines, let tabs):
            o["version"] = NSNumber(value: version); o["provider_id"] = providerID; o["install_id"] = installID
            o["secret"] = secret.value; o["engines"] = engines; o["tabs"] = tabs.map(announceObject)
        case .helloAck(let bundle, let sha):
            o["agent_bundle"] = bundle; o["agent_bundle_sha"] = sha
        case .call(let id, let method, let params):
            o["id"] = NSNumber(value: id); o["method"] = method; o["params"] = params.foundationValue
        case .result(let id, let result, let error):
            o["id"] = NSNumber(value: id)
            if let result { o["result"] = result.foundationValue }; if let error { o["error"] = error.foundationValue }
        case .event(let name, let payload):
            o["name"] = name; o["payload"] = payload.foundationValue
        case .cdpAttach(let target), .cdpDetach(let target), .userInput(let target):
            o["targetId"] = target
        case .cdp(let target, let message):
            o["targetId"] = target
            o["message"] = message
        case .input(let event):
            o["event"] = event.foundationValue
        case .leaseUser(let op, let target, let actor):
            o["op"] = op
            if let target { o["targetId"] = target }
            if let actor { o["actor"] = actor }
        case .lease(let target, let lease):
            o["targetId"] = target
            o["lease"] = lease.map(leaseObject) ?? NSNull()
        case .tabAccess(let target, let access, let override, let extensions):
            o["targetId"] = target
            o["extension_host_access"] = access
            o["user_override"] = override
            if !extensions.isEmpty { o["extensions"] = extensions }
        case .unknown:
            break
        }
        return o
    }

    /// Decodes one frame body (no length prefix).
    public static func decode(_ body: Data) throws(ProviderCodecError) -> ProviderFrame {
        if let fast = body.withUnsafeBytes({ raw -> ProviderFrame? in decodeFastPath(raw.bindMemory(to: UInt8.self)) }) {
            return fast
        }
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { throw .notJSON }
        let f = Fields(object: object, tag: object["t"] as? String ?? "")
        switch f.tag {
        case "hello":
            let tabs = try (object["tabs"] as? [Any] ?? []).map { item throws(ProviderCodecError) in
                try announce(Fields(object: item as? [String: Any] ?? [:], tag: "TabAnnounce"))
            }
            return .hello(version: UInt32(clamping: try f.uint("version")), providerID: try f.string("provider_id"),
                          installID: try f.string("install_id"), secret: ProviderSecret(try f.string("secret")),
                          engines: try f.strings("engines"), tabs: tabs)
        case "hello.ack":
            return .helloAck(agentBundle: try f.string("agent_bundle"), agentBundleSHA: try f.string("agent_bundle_sha"))
        case "call":
            return .call(id: try f.uint("id"), method: try f.string("method"), params: f.json("params") ?? .null)
        case "result":
            return .result(id: try f.uint("id"), result: f.json("result"), error: f.json("error"))
        case "event":
            return .event(name: try f.string("name"), payload: f.json("payload") ?? .null)
        case "cdp.attach": return .cdpAttach(targetID: try f.string("targetId"))
        case "cdp.detach": return .cdpDetach(targetID: try f.string("targetId"))
        case "cdp": return .cdp(targetID: try f.string("targetId"), message: try f.string("message"))
        case "user.input": return .userInput(targetID: try f.string("targetId"))
        case "lease.user":
            return .leaseUser(op: try f.string("op"), targetID: object["targetId"] as? String, actor: object["actor"] as? String)
        case "input":
            guard let event = f.json("event"), case .object = event else { throw .missing(field: "event", in: "input") }
            return .input(event: event)
        case "lease":
            let lease = try (object["lease"] as? [String: Any]).map { item throws(ProviderCodecError) in
                try leaseValue(Fields(object: item, tag: "Lease"))
            }
            return .lease(targetID: try f.string("targetId"), lease: lease)
        case "tab.access":
            return .tabAccess(targetID: try f.string("targetId"), extensionHostAccess: try f.bool("extension_host_access"),
                              userOverride: (try? f.bool("user_override")) ?? false,
                              extensions: (try? f.strings("extensions")) ?? [])
        case "": throw .missing(field: "t", in: "frame")
        default: return .unknown(tag: f.tag)
        }
    }

    static func decodeFastPath(_ buf: UnsafeBufferPointer<UInt8>) -> ProviderFrame? {
        let count = buf.count
        var i = 0
        @inline(__always) func isWS(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
        while i < count && isWS(buf[i]) { i += 1 }
        guard i < count, buf[i] == 0x7B else { return nil }
        i += 1; while i < count && isWS(buf[i]) { i += 1 }
        guard i < count, buf[i] != 0x7D else { return nil }
        var tag: String?; var targetID: String?; var message: String?
        var op: String?; var actor: String?; var bundle: String?; var sha: String?
        while i < count {
            guard buf[i] == 0x22 else { return nil }
            let kStart = i + 1; var kEnd = kStart
            while kEnd < count { let c = buf[kEnd]; if c == 0x5C || c < 0x20 { return nil }; if c == 0x22 { break }; kEnd += 1 }
            guard kEnd < count else { return nil }
            i = kEnd + 1; while i < count && isWS(buf[i]) { i += 1 }
            guard i < count, buf[i] == 0x3A else { return nil }
            i += 1; while i < count && isWS(buf[i]) { i += 1 }
            guard i < count, buf[i] == 0x22, let (val, nextIdx) = readJSONString(buf, from: i) else { return nil }
            i = nextIdx
            switch kEnd - kStart {
            case 1 where buf[kStart] == 0x74: if tag != nil { return nil }; tag = val
            case 2 where buf[kStart] == 0x6F && buf[kStart + 1] == 0x70: if op != nil { return nil }; op = val
            case 5 where eq(buf, kStart, "actor"): if actor != nil { return nil }; actor = val
            case 7 where eq(buf, kStart, "message"): if message != nil { return nil }; message = val
            case 8 where eq(buf, kStart, "targetId"): if targetID != nil { return nil }; targetID = val
            case 12 where eq(buf, kStart, "agent_bundle"): if bundle != nil { return nil }; bundle = val
            case 16 where eq(buf, kStart, "agent_bundle_sha"): if sha != nil { return nil }; sha = val
            default: break
            }
            while i < count && isWS(buf[i]) { i += 1 }
            guard i < count else { return nil }
            if buf[i] == 0x2C { i += 1; while i < count && isWS(buf[i]) { i += 1 }; continue }
            guard buf[i] == 0x7D else { return nil }
            i += 1; while i < count && isWS(buf[i]) { i += 1 }
            guard i == count else { return nil }
            break
        }
        switch tag {
        case "cdp": guard let targetID, let message else { return nil }; return .cdp(targetID: targetID, message: message)
        case "cdp.attach": guard let targetID else { return nil }; return .cdpAttach(targetID: targetID)
        case "cdp.detach": guard let targetID else { return nil }; return .cdpDetach(targetID: targetID)
        case "user.input": guard let targetID else { return nil }; return .userInput(targetID: targetID)
        case "lease.user": guard let op else { return nil }; return .leaseUser(op: op, targetID: targetID, actor: actor)
        case "hello.ack": guard let bundle, let sha else { return nil }; return .helloAck(agentBundle: bundle, agentBundleSHA: sha)
        default: return nil
        }
    }

    @inline(__always)
    private static func eq(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { litBuf in
            guard let b = buf.baseAddress, let l = litBuf.baseAddress else { return false }
            return memcmp(b + start, l, litBuf.count) == 0
        }
    }

    private static func readJSONString(_ buf: UnsafeBufferPointer<UInt8>, from quote: Int) -> (String, Int)? {
        let count = buf.count, start = quote + 1; var i = start, hasEscape = false
        while i < count {
            let c = buf[i]
            if c == 0x22 { break }
            if c == 0x5C { hasEscape = true; i += 2; guard i <= count else { return nil }; continue }
            if c < 0x20 { return nil }
            i += 1
        }
        guard i < count else { return nil }
        if !hasEscape { return (String(decoding: UnsafeBufferPointer(rebasing: buf[start..<i]), as: UTF8.self), i + 1) }
        var out: [UInt8] = []; out.reserveCapacity(i - start); var j = start
        while j < i {
            let c = buf[j]; j += 1
            guard c == 0x5C else { out.append(c); continue }
            guard j < i else { return nil }
            let esc: UInt8
            switch buf[j] {
            case 0x22: esc = 0x22; case 0x5C: esc = 0x5C; case 0x2F: esc = 0x2F; case 0x62: esc = 0x08
            case 0x66: esc = 0x0C; case 0x6E: esc = 0x0A; case 0x72: esc = 0x0D; case 0x74: esc = 0x09
            default: return nil
            }
            out.append(esc); j += 1
        }
        return (String(decoding: out, as: UTF8.self), i + 1)
    }

    static func announceObject(_ tab: ProviderTabAnnounce) -> [String: Any] {
        var object: [String: Any] = ["targetId": tab.targetID, "engine": tab.engine, "workspace": tab.workspace, "profile": tab.profile,
                                     "url": tab.url, "title": tab.title, "visible": tab.visible]
        if tab.inputScale != 1 { object["inputScale"] = tab.inputScale }
        if tab.touch { object["touch"] = true }
        if tab.incognito { object["incognito"] = true }
        return object
    }

    static func announce(_ f: Fields) throws(ProviderCodecError) -> ProviderTabAnnounce {
        ProviderTabAnnounce(targetID: try f.string("targetId"), engine: try f.string("engine"),
                            workspace: try f.string("workspace"), profile: try f.string("profile"),
                            url: try f.string("url"), title: (try? f.string("title")) ?? "",
                            visible: (try? f.bool("visible")) ?? false,
                            inputScale: (f.object["inputScale"] as? NSNumber)?.doubleValue ?? 1,
                            touch: (f.object["touch"] as? Bool) ?? false,
                            incognito: (f.object["incognito"] as? Bool) ?? false)
    }

    static func leaseObject(_ lease: ProviderLease) -> [String: Any] {
        var o: [String: Any] = ["session": lease.session, "actor": lease.actor, "origin": lease.origin,
                                "label": lease.label, "since_ms": NSNumber(value: lease.sinceMs)]
        if let onBehalfOf = lease.onBehalfOf { o["on_behalf_of"] = onBehalfOf }
        if let state = lease.state { o["state"] = state }
        if let terminal = lease.terminal { o["terminal"] = terminal }
        return o
    }

    static func leaseValue(_ f: Fields) throws(ProviderCodecError) -> ProviderLease {
        ProviderLease(session: try f.string("session"), actor: try f.string("actor"),
                      onBehalfOf: f.object["on_behalf_of"] as? String, origin: try f.string("origin"),
                      label: try f.string("label"), sinceMs: try f.uint("since_ms"),
                      state: f.object["state"] as? String, terminal: f.object["terminal"] as? String)
    }

    /// Typed field reads with serde's errors (a missing or mistyped field).
    struct Fields {
        let object: [String: Any]
        let tag: String
        func string(_ key: String) throws(ProviderCodecError) -> String {
            guard let value = object[key] as? String else { throw .missing(field: key, in: tag) }; return value
        }
        func strings(_ key: String) throws(ProviderCodecError) -> [String] {
            guard let value = object[key] as? [String] else { throw .missing(field: key, in: tag) }; return value
        }
        func bool(_ key: String) throws(ProviderCodecError) -> Bool {
            guard let number = object[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw .missing(field: key, in: tag) }
            return number.boolValue
        }
        /// A non-negative integer (u32/u64 on the Rust side).
        func uint(_ key: String) throws(ProviderCodecError) -> UInt64 {
            guard let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue >= 0, number.doubleValue == number.doubleValue.rounded() else { throw .missing(field: key, in: tag) }
            return number.uint64Value
        }
        /// A JSON value; absent and `null` are both nil.
        func json(_ key: String) -> DriverJSON? {
            guard let value = object[key], !(value is NSNull) else { return nil }; return DriverJSON(foundation: value)
        }
    }
}

/// Splits a byte stream into frames (the reader side of the framing).
public nonisolated struct ProviderFrameDecoder: Sendable {
    private var buffer: [UInt8] = []
    private var head = 0
    public let maxFrameBytes: Int

    public init(maxFrameBytes: Int = ProviderCodec.maxFrameBytes) { self.maxFrameBytes = maxFrameBytes }

    public mutating func push(_ bytes: UnsafeRawBufferPointer) { buffer.append(contentsOf: bytes) }
    public mutating func push(_ data: Data) { buffer.append(contentsOf: data) }

    /// The next whole frame, nil while the buffer holds only part of one.
    public mutating func next() throws(ProviderCodecError) -> ProviderFrame? {
        guard buffer.count - head >= 4 else { return nil }
        let length = (Int(buffer[head]) << 24) | (Int(buffer[head + 1]) << 16)
            | (Int(buffer[head + 2]) << 8) | Int(buffer[head + 3])
        guard length <= maxFrameBytes else { throw .tooLarge(length) }
        guard buffer.count - head - 4 >= length else { return nil }
        let bodyStart = head + 4
        let fastFrame: ProviderFrame? = buffer.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            return ProviderCodec.decodeFastPath(UnsafeBufferPointer(start: base + bodyStart, count: length))
        }
        let body: Data? = fastFrame == nil ? Data(buffer[bodyStart..<bodyStart + length]) : nil
        head = bodyStart + length
        if head == buffer.count {
            buffer.removeAll(keepingCapacity: true); head = 0
        } else if head > 1 << 16, head * 2 > buffer.count {
            buffer.removeFirst(head); head = 0
        }
        if let fastFrame { return fastFrame }
        return try ProviderCodec.decode(body ?? Data())
    }
}
