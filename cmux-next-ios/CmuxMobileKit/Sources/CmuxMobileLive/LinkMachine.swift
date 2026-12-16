import struct CmuxMobileModel.MacDevice
import CmuxMobileTransport
import Foundation

/// The connection to the selected Mac as a pure state machine: events in,
/// effects out. `LinkController` runs the effects (dial, close, timers);
/// tests drive the machine directly.
///
/// A generation number tags every dial and timer, so a late result from a
/// dial the machine already abandoned (transport switch, Mac change) is
/// ignored. A dial restarted while it was in flight (a network change, the
/// Mac back on signaling, the app back from the background) is not
/// abandoned: it races the new one (``racing``).
public struct LinkMachine: Sendable {
    /// The Mac to keep a link to.
    public struct Target: Equatable, Sendable {
        public var macID: String
        public var name: String
        public var isOnline: Bool

        public init(macID: String, name: String, isOnline: Bool) {
            self.macID = macID
            self.name = name
            self.isOnline = isOnline
        }
    }

    public enum Phase: Equatable, Sendable {
        /// No Mac selected.
        case idle
        /// The selected Mac's presence is offline, or a dial made while it said
        /// so failed; no dial until presence brings it back or a surface of
        /// the Mac opens (``Event/open``).
        case macOffline
        case connecting(TransportKind, attempt: Int)
        case connected(TransportKind, LinkPathKind, rttMillis: UInt32?)
        /// The last dial or link failed; the next dial is scheduled.
        case waiting(TransportKind, attempt: Int, reason: String, retryIn: Duration)
        /// The account's session was revoked: the cmux service refused even a
        /// freshly minted token. Nothing redials (a retry cannot succeed); the
        /// person is asked to sign in again. Nothing leaves it, an untarget
        /// (an idle link closed) and a retarget included: sign-out ends this
        /// machine's controller (`LiveCoordinator.stop` closes every session),
        /// and the next sign-in starts new ones.
        case signedOut
    }

    public enum Event: Equatable, Sendable {
        case target(Target?)
        case transport(TransportKind)
        /// Debug relay-only mode on or off; a change redials.
        case relayOnly(Bool)
        /// Debug UDP-blocked mode on or off; a change redials.
        case blockUDP(Bool)
        case dialSucceeded(generation: Int, path: LinkPathKind)
        case dialFailed(generation: Int, reason: String)
        /// The dial of `generation` found no way to the Mac on this network
        /// (PROTOCOL.md "When no path works"); its `dialFailed` follows.
        case networkBlocked(generation: Int, NetworkBlock)
        /// The link reported a new path or RTT.
        case linkUpdated(generation: Int, path: LinkPathKind, rttMillis: UInt32?)
        /// The WebRTC media session beside a WireGuard link changed.
        case mediaUpdated(generation: Int, VideoMediaState)
        case linkDropped(generation: Int, reason: String)
        case retryDue(generation: Int)
        /// The app came to the foreground (or the network came back).
        case foreground
        /// A surface of this Mac opened on screen (a terminal tab, a browser
        /// tab): try the link now, whatever presence last said. A cached or
        /// stale "offline" is never shown without a dial behind it (Leo,
        /// 2026-11-21: "it just says like, you know, cosmic gray is offline
        /// or something. But like clearly it wasn't").
        case open
        /// The scene actually entered the background; links may go stale
        /// while iOS suspends the process. Inactive scenes do not count.
        case background
        /// The scene became active after an unknown time away. Replace any link kept across
        /// suspension.
        case resume
        /// The scene became active `after` this long in the background. Under
        /// ``shortSuspend`` the live link is kept and probed, never closed: an app switch
        /// leaves every channel, attach and chat in place (Leo, 2026-11-22, #51007). Longer,
        /// the link stays beside the redial (make before break).
        case resumed(after: Duration)
        case probeFailed(generation: Int, reason: String)
        /// A presence frame says the target Mac's signaling socket is up
        /// (again): its host may have restarted under a live link, whose
        /// peer is then gone. Probe now, not at the next heartbeat.
        case macSignaled
        /// A presence frame says the target Mac's signaling socket is still open but has gone
        /// quiet (the service's `awake: false`: no ping from the Mac within 45 s). The opposite
        /// of ``macSignaled``: nothing about the Mac is newly reachable, so a dial in flight or
        /// a retry wait is left alone. A live link is probed, as for any presence frame.
        case macQuiet
        /// The phone's network changed or came back (the path monitor). A
        /// dial in flight started on the old path, and its offer may have
        /// gone out on a socket that died with it: start it again on the new
        /// one, as for `macSignaled`. A live link roams in place (the dialer's
        /// `networkChanged`), so it is left alone.
        case networkChanged
        /// The dial of `generation` failed because the account's session was
        /// revoked (``Phase/signedOut``).
        case signedOut(generation: Int)
        /// The link kept beside a redial (``LinkMachine/standby``) answered a
        /// probe: its path is back, so it is the link again and the redial
        /// is dropped. Its channels never closed.
        case standbyAlive(generation: Int, path: LinkPathKind, rttMillis: UInt32?)
        /// The standby link closed, or stayed silent past
        /// ``LinkController/standbyLimit``.
        case standbyLost(generation: Int)
        /// The link kept after an unanswered probe has had its first standby probe's time
        /// (``LinkController/standbySettle``): a redial that landed meanwhile is the link now
        /// (``LinkMachine/landed``), and one that lands later is the link at once.
        case standbySettled(generation: Int)
    }

    public enum Effect: Equatable, Sendable {
        case dial(generation: Int, macID: String, transport: TransportKind)
        /// Close the current link (if any) and drop its channels.
        case close
        case scheduleRetry(generation: Int, after: Duration)
        /// Ping the live link; a failure comes back as `probeFailed`.
        case probe(generation: Int)
        /// Ping the live link with a short timeout (presence changed under it).
        case quickProbe(generation: Int)
        /// Keep the live link (and every channel on it) as the standby
        /// instead of closing it; a dial follows. Make before break: a
        /// blackout (an elevator, a dead NAT mapping) that ends before the
        /// new dial lands resumes on the old link with nothing re-attached.
        case keepStandby
        /// The standby link is the link again, under `generation`: watch and
        /// probe it, cancel the redial. Nothing is re-attached.
        case promoteStandby(generation: Int)
        /// Close the standby link (the redial won, or it died).
        case closeStandby
        /// The redial's link, held back while the kept link could still answer (``landed``),
        /// is the link under `generation`: hand it to the coordinator and start its liveness.
        case handOver(generation: Int)
    }

    public private(set) var phase: Phase = .idle
    public private(set) var target: Target?
    public private(set) var transport: TransportKind
    /// Debug "simulate distant network": dials skip every direct path.
    public private(set) var relayOnly: Bool
    /// Debug "simulate a network that blocks UDP": WireGuard rides TURN over TLS.
    public private(set) var blockUDP: Bool
    public private(set) var generation = 0
    /// An earlier dial still allowed to land beside the current one: a dial in flight that a
    /// network change, the Mac's return or a resume restarted. Whichever of the two is up first
    /// is the link, under the current generation; the other closes when it lands. Abandoning it
    /// instead closed a link the Mac had just brought up (20 of 24 links that closed within 1 s
    /// on 2026-12-05 had a second dial in flight; ios-link-stability).
    public private(set) var racing: Int?
    /// The generation of a link kept beside a redial after its probe failed
    /// (``Effect/keepStandby``); nil when there is none.
    public private(set) var standby: Int?
    /// Whether a redial that lands while the kept link's first standby probe is still out waits
    /// for that probe (``landed``). On in the app (``LinkController``); a machine driven directly
    /// lands a redial at once, as before.
    public var holdsLandedDial = false
    /// The link kept after an unanswered probe has not had its first standby probe's time yet
    /// (until ``Event/standbySettled``). A probe that goes unanswered on a link that carried
    /// traffic a moment ago is most often a slow answer: on 2026-12-11 the kept link answered
    /// 0.1 to 0.6 s later in 9 of 11 such cases, and in the other two the redial landed 0.8 and
    /// 1.0 s after the probe failed, before the kept link's first standby probe had its second,
    /// and replaced a link the Mac was still serving (every channel reopened, every list read
    /// again).
    public private(set) var standbyUnsettled = false
    /// The path of a redial that landed while ``standbyUnsettled``: not the link yet. The kept
    /// link answering (``Event/standbyAlive``) wins, and this one closes without ever being
    /// handed over; else it is the link once the kept one settles or is lost
    /// (``Effect/handOver``). The phase stays `.connecting` meanwhile.
    public private(set) var landed: LinkPathKind?
    public private(set) var isBackgrounded = false
    /// The current link's WebRTC media session (browser video), `off` between links.
    public private(set) var media: VideoMediaState = .off
    /// The last dial found no way to the Mac on this network (`network_blocked`):
    /// what the status line says (once the quiet bound passed) while the quiet
    /// retries go on, until a dial succeeds or the target or transport changes.
    public private(set) var networkBlock: NetworkBlock?
    /// The dial whose `networkBlocked` set ``networkBlock``: a later dial that
    /// fails for another reason (no `networkBlocked` before its `dialFailed`,
    /// say the Mac went to sleep) clears it, so the line never blames the
    /// network for a failure it did not cause.
    private var networkBlockGeneration: Int?
    /// Retry delays in seconds after the silent retries; the last one repeats.
    public var backoff: [Int] = [1, 2, 4, 8, 15, 30]
    /// Failed dials retried at once, before any failure shows.
    public static let silentRetries = 1
    /// A background shorter than this keeps the link: a quick probe, no redial. The Mac
    /// closes a link it heard nothing on for 20 s (`LinkConfig` `keepalive_timeout`,
    /// cmux-mobile-link link.rs), so a link suspended for less is alive on its side.
    public static let shortSuspend: Duration = .seconds(20)
    /// Whether an unanswered probe keeps the link beside the redial
    /// (``Effect/keepStandby``). Off only in tests that measure the old way.
    public var keepsStandby = true

    public init(transport: TransportKind, relayOnly: Bool = false, blockUDP: Bool = false) {
        self.transport = transport
        self.relayOnly = relayOnly
        self.blockUDP = blockUDP
    }

    public mutating func handle(_ event: Event) -> [Effect] {
        if case .signedOut = phase {
            // Terminal: no dial, probe or retry. A target change (`applyLinks`
            // closing an idle link, then opening it again) is recorded, never
            // dialed: the same refused session cannot connect.
            if case .target(let next) = event { target = next }
            return []
        }
        switch event {
        case .signedOut(let gen):
            guard gen == generation else { return [] }
            return reset(to: .signedOut)
        case .background:
            isBackgrounded = true
            return []
        case .resume:
            let wasBackgrounded = isBackgrounded
            isBackgrounded = false
            if wasBackgrounded, isActive {
                return dial(attempt: 1, closing: true)
            }
            return handle(.foreground)
        case .resumed(let away):
            let wasBackgrounded = isBackgrounded
            isBackgrounded = false
            guard wasBackgrounded, isActive else { return handle(.foreground) }
            switch phase {
            case .connected:
                // Short: the link is alive on the Mac. Keep it and every channel on it; an
                // unanswered probe takes the probe-failed path (standby beside a redial).
                if away < Self.shortSuspend { return [.quickProbe(generation: generation)] }
                // Long: the link may be stale. Dial at once, but keep it beside the dial; if it
                // answers first, nothing was re-attached.
                guard keepsStandby else { return dial(attempt: 1, closing: true) }
                let kept = generation
                let effects = dropStandby() + [.keepStandby] + dial(attempt: 1, closing: false)
                standby = kept
                return effects
            // A dial in flight across the suspension may have gone out on a socket that died
            // with it: start one on the path the phone has now, and let the first one land if
            // it can.
            case .connecting:
                // A redial already landed and waits for the kept link's verdict: nothing to dial.
                if landed != nil { return [] }
                return redialRacing(attempt: 1)
            // A retry waiting out its backoff: dial now.
            default: return dial(attempt: 1, closing: false)
            }
        case .target(let next):
            let sameMac = next?.macID == target?.macID
            if !sameMac { networkBlock = nil }
            target = next
            guard let next else { return reset(to: .idle) }
            if !next.isOnline {
                // Presence is signaling, the link is peer to peer: a reset of
                // the Mac's signaling socket (a Worker deploy) says "offline"
                // for a moment while the link is fine. Keep it and probe it;
                // a dead one fails the probe (termfix-r13 D2a, T-LIFE-17).
                if sameMac, case .connected = phase { return [.quickProbe(generation: generation)] }
                // A dial a surface asked for (``Event/open``) is left to finish:
                // its own failure says whether the Mac is offline.
                if sameMac, case .connecting = phase { return [] }
                // Already offline for this Mac: nothing new, and a link kept beside it
                // (``standby``, below) goes on being probed.
                if sameMac, case .macOffline = phase { return [] }
                return reset(to: .macOffline)
            }
            if sameMac, isActive { return [] }
            return dial(attempt: 1, closing: true)
        case .transport(let next):
            guard next != transport else { return [] }
            transport = next
            networkBlock = nil
            guard let target, target.isOnline else { return [] }
            return dial(attempt: 1, closing: true)
        case .relayOnly(let next):
            guard next != relayOnly else { return [] }
            relayOnly = next
            guard let target, target.isOnline else { return [] }
            return dial(attempt: 1, closing: true)
        case .blockUDP(let next):
            guard next != blockUDP else { return [] }
            blockUDP = next
            // WebRTC ignores it: no redial (the next WireGuard dial uses it).
            guard transport == .wireGuard, let target, target.isOnline else { return [] }
            return dial(attempt: 1, closing: true)
        case .dialSucceeded(let gen, let path):
            guard accepts(dial: gen) else { return [] }
            // The first of two racing dials to land is the link, under the current generation.
            racing = nil
            networkBlock = nil
            // The kept link's first standby probe is still out: it may answer yet, and then it
            // is the link with every channel as it was. The redial's link waits for that.
            if standby != nil, standbyUnsettled {
                landed = path
                return []
            }
            phase = .connected(transport, path, rttMillis: nil)
            // The new link is up: the old one beside it has nothing left to do.
            return dropStandby()
        case .standbySettled(let gen):
            guard gen == standby, standbyUnsettled else { return [] }
            standbyUnsettled = false
            guard let path = landed else { return [] }
            landed = nil
            phase = .connected(transport, path, rttMillis: nil)
            return dropStandby() + [.handOver(generation: generation)]
        case .standbyAlive(let gen, let path, let rtt):
            guard gen == standby else { return [] }
            standby = nil
            standbyUnsettled = false
            switch phase {
            // `.macOffline`: the link kept while presence called its Mac offline answered.
            case .connecting, .waiting, .macOffline:
                generation += 1
                racing = nil
                // A redial that landed meanwhile closes (``Effect/promoteStandby``).
                landed = nil
                networkBlock = nil
                phase = .connected(transport, path, rttMillis: rtt)
                return [.promoteStandby(generation: generation)]
            default:
                return [.closeStandby]
            }
        case .standbyLost(let gen):
            guard gen == standby else { return [] }
            var effects = dropStandby()
            // The kept link is gone: a redial that waited for it is the link.
            if let path = landed {
                landed = nil
                phase = .connected(transport, path, rttMillis: nil)
                effects.append(.handOver(generation: generation))
            }
            return effects
        case .networkBlocked(let gen, let block):
            guard gen == generation, case .connecting = phase else { return [] }
            networkBlock = block
            networkBlockGeneration = gen
            return []
        case .dialFailed(let gen, let reason):
            // The earlier of two racing dials failed: the current one goes on.
            if gen == racing, gen != generation {
                racing = nil
                return []
            }
            guard gen == generation, case .connecting(_, let attempt) = phase else { return [] }
            // The earlier of two racing dials landed and is held for the kept link's answer
            // (``landed``): the later one, given up when it landed, is no failure. A retry here
            // would drop the held link and dial a third.
            if landed != nil { return [] }
            if networkBlockGeneration != gen { networkBlock = nil }
            // Presence said offline and a dial (``Event/open``) confirmed it:
            // offline now, no retry loop until presence brings the Mac back.
            if target?.isOnline == false {
                generation += 1
                racing = nil
                media = .off
                phase = .macOffline
                return []
            }
            // The first failure retries at once and says nothing: most are a
            // signaling socket the service just reset (a deploy resets them
            // all) or a stale warm socket, and the next dial opens a new one.
            if attempt <= Self.silentRetries {
                // An earlier dial still racing may yet land; the retry races it too.
                let earlier = racing
                let effects = dial(attempt: attempt + 1, closing: false)
                racing = earlier
                return effects
            }
            return wait(attempt: attempt, reason: reason)
        case .linkUpdated(let gen, let path, let rtt):
            guard gen == generation, case .connected(let kind, _, let oldRTT) = phase else { return [] }
            phase = .connected(kind, path, rttMillis: rtt ?? oldRTT)
            return []
        case .mediaUpdated(let gen, let state):
            guard gen == generation, phase.isConnected else { return [] }
            media = state
            return []
        case .linkDropped(let gen, _), .probeFailed(let gen, _):
            // The redial's link closed while it waited for the kept link's verdict: dial again,
            // the kept link still beside it.
            if landed != nil, gen == generation, case .linkDropped = event {
                return dial(attempt: 1, closing: false)
            }
            guard gen == generation, case .connected = phase else { return [] }
            if target?.isOnline == false {
                // Presence says offline and the probe went unanswered, but the link has not
                // closed. Presence is the Mac's signaling socket, which resets on its own a few
                // times an hour and is back in a second or two; the probe that follows has
                // 1.5 s, less than one round trip on a slow relay (2026-12-10 07:43:54Z: a 1.0 s
                // signaling reset, the link at 1.5 to 3.8 s RTT, and this closed a link the Mac
                // was still serving: "peer closed the link", then "Reconnecting"). Nothing is
                // dialed while presence says offline, and the link is kept and probed: if it
                // answers it is the link again with every channel as it was; if it is really
                // dead it closes or runs out its standby limit.
                if case .probeFailed = event, keepsStandby, !isBackgrounded {
                    let kept = generation
                    let effects = dropStandby()
                    generation += 1
                    racing = nil
                    media = .off
                    phase = .macOffline
                    standby = kept
                    return effects + [.keepStandby]
                }
                // The link closed: nothing to dial until presence brings the Mac back.
                return reset(to: .macOffline)
            }
            // A probe went unanswered on a link that has not closed: the path
            // may only be dark for a while (an elevator, a cell handover, a
            // NAT mapping that died). Keep it beside the redial and keep
            // probing it; whichever answers first carries on. In the
            // background iOS may suspend the process under it, so it closes.
            if case .probeFailed = event, keepsStandby, !isBackgrounded {
                let kept = generation
                let effects = dropStandby() + [.keepStandby] + dial(attempt: 1, closing: false)
                standby = kept
                standbyUnsettled = holdsLandedDial
                return effects
            }
            // Redial at once; a failure then takes the usual retry path.
            return [.close] + dial(attempt: 1, closing: false)
        case .macSignaled:
            switch phase {
            case .connected: return [.quickProbe(generation: generation)]
            // The Mac just came back: dial now, not at the end of the backoff.
            case .waiting(_, let attempt, _, _): return dial(attempt: attempt + 1, closing: false)
            case .connecting where landed != nil: return []
            // A dial in flight sent its offer to a host that was down or
            // restarting (a cmux-mobile-host kill: back on signaling in 1.6 s, the
            // offer unanswered until the 25 s dial timeout). Presence frames
            // come only when a Mac's socket connects, closes or is renamed, so
            // this restarts a dial only when the host is newly reachable. The dial in flight
            // may still land (the Mac answered it after all): it races the new one.
            case .connecting(_, let attempt): return redialRacing(attempt: attempt)
            default: return []
            }
        case .macQuiet:
            if case .connected = phase { return [.quickProbe(generation: generation)] }
            return []
        case .networkChanged:
            switch phase {
            case .waiting(_, let attempt, _, _): return dial(attempt: attempt + 1, closing: false)
            case .connecting where landed != nil: return []
            // Without this a retry dial on the dead path waited out its whole
            // dial timeout (25 s) and then a backoff step after the network
            // was back (iOS reliability matrix, network_back_during_inflight_dial). The dial in
            // flight is not abandoned: a path monitor update with the old path still up (a
            // second interface came or went) leaves it working, and it races the new one.
            case .connecting(_, let attempt): return redialRacing(attempt: attempt)
            default: return []
            }
        case .retryDue(let gen):
            guard gen == generation, case .waiting(_, let attempt, _, _) = phase else { return [] }
            return dial(attempt: attempt + 1, closing: false)
        case .open:
            switch phase {
            case .macOffline: return dial(attempt: 1, closing: false)
            case .waiting(_, let attempt, _, _): return dial(attempt: attempt + 1, closing: false)
            default: return []
            }
        case .foreground:
            switch phase {
            case .waiting(_, let attempt, _, _): return dial(attempt: attempt + 1, closing: false)
            case .connected: return [.probe(generation: generation)]
            default: return []
            }
        }
    }

    /// What a `presence` frame for the target Mac tells the machine: nil for an offline one (the
    /// target's `isOnline` carries that, ``Event/target``).
    ///
    /// The service sends a frame for an online Mac in two opposite cases. Its socket connected,
    /// or it pings again after a silence (`awake` true, or nil before a new socket's first ping):
    /// the Mac is newly reachable (``Event/macSignaled``). Or its socket is still open and went
    /// quiet (`awake` false, sent 46 s after its last ping, team-hub.ts `announceFlips`): the Mac
    /// is asleep, cut off or stopped, and a dial started now reaches nobody
    /// (``Event/macQuiet``). Read as the first, that frame restarted a dial in flight while the
    /// Mac was still away (2026-12-13, verify/T3b).
    public static func presenceEvent(online: Bool, awake: Bool?) -> Event? {
        guard online else { return nil }
        return awake == false ? .macQuiet : .macSignaled
    }

    /// Whether a link that dial `generation` brought up is the link: the current dial's, or
    /// the earlier dial racing it, while the machine is still connecting.
    public func accepts(dial generation: Int) -> Bool {
        guard case .connecting = phase else { return false }
        return generation == self.generation || generation == racing
    }

    private var isActive: Bool {
        switch phase {
        case .connecting, .connected, .waiting: true
        case .idle, .macOffline, .signedOut: false
        }
    }

    private mutating func reset(to next: Phase) -> [Effect] {
        let wasActive = isActive
        // A link kept beside `.macOffline` (not an active phase) still has to close.
        let keptOnly = !wasActive && standby != nil
        generation += 1
        media = .off
        phase = next
        standby = nil
        standbyUnsettled = false
        landed = nil
        racing = nil
        return wasActive ? [.close] : (keptOnly ? [.closeStandby] : [])
    }

    /// Forget the standby link; the effect that closes it, if there was one.
    private mutating func dropStandby() -> [Effect] {
        guard standby != nil else { return [] }
        standby = nil
        standbyUnsettled = false
        return [.closeStandby]
    }

    private mutating func dial(attempt: Int, closing: Bool) -> [Effect] {
        guard let target else { return [] }
        let wasActive = isActive
        generation += 1
        racing = nil
        landed = nil
        media = .off
        phase = .connecting(transport, attempt: attempt)
        let effects: [Effect] = [.dial(generation: generation, macID: target.macID, transport: transport)]
        // `.close` closes the standby link too.
        if closing && wasActive {
            standby = nil
            standbyUnsettled = false
        }
        return closing && wasActive ? [.close] + effects : effects
    }

    /// Starts the dial again, keeping the one in flight as ``racing`` (at most one earlier dial
    /// races: an older one closes when it lands).
    private mutating func redialRacing(attempt: Int) -> [Effect] {
        let earlier = generation
        let effects = dial(attempt: attempt, closing: false)
        racing = earlier
        return effects
    }

    private mutating func wait(attempt: Int, reason: String) -> [Effect] {
        generation += 1
        racing = nil
        landed = nil
        media = .off
        let seconds = backoff[min(max(attempt - 1 - Self.silentRetries, 0), backoff.count - 1)]
        phase = .waiting(transport, attempt: attempt, reason: reason, retryIn: .seconds(seconds))
        return [.scheduleRetry(generation: generation, after: .seconds(seconds))]
    }
}

extension LinkMachine.Phase {
    /// How long a link may stay down (connecting or retrying) before the
    /// terminals say the Mac is offline (T-LIFE-13: within 5 s).
    public static let offlineAfter: Duration = .seconds(4)

    /// Whether terminal tabs show their Mac as offline (last frame kept,
    /// no "Reattaching…" spinner) after the link has been down this long.
    /// A first dial still under way is not called offline: only one that
    /// failed (the Mac did not answer) or presence says so.
    public func showsTerminalsOffline(notConnectedFor down: Duration) -> Bool {
        switch self {
        case .idle, .connected: false
        case .macOffline, .signedOut: true
        case .waiting(_, _, let reason, _) where reason == LinkController.reason(LinkError(code: "offline", message: "")): true
        // A first dial gets longer (a slow connect is not a dead Mac), but
        // never unbounded: one after a lost link can wait out its whole dial
        // timeout (r13 review).
        case .connecting(_, let attempt) where attempt <= 1: down >= Self.offlineAfter * 2
        case .connecting, .waiting: down >= Self.offlineAfter
        }
    }

    /// One short line for the Mac's section header and Settings. Transport,
    /// path, latency, and daemon failures remain available to diagnostics;
    /// the normal UI says what the person can do next. `block`: the network
    /// blocks the link (``LinkMachine/networkBlock``): while it is down, the
    /// line says so and what to do (the caller holds it for the shared quiet
    /// bound, `LiveCoordinator.statusLines`), and the quiet retries go on
    /// beneath it.
    public func statusLine(macName _: String, media _: VideoMediaState = .off, block: NetworkBlock? = nil) -> String? {
        if let block {
            switch self {
            case .connecting, .waiting: return block.statusLine
            default: break
            }
        }
        return switch self {
        case .idle: nil
        case .macOffline: "Offline"
        case .signedOut: "Signed out"
        case .connecting: "Reconnecting…"
        case .connected: "Connected"
        case .waiting(_, _, let reason, _):
            reason == LinkController.reason(LinkError(code: "offline", message: ""))
                ? "Offline"
                : "Reconnecting…"
        }
    }

    /// Technical detail for the explicit diagnostics disclosure only.
    public func diagnosticLine(macName: String, media: VideoMediaState = .off, block: NetworkBlock? = nil) -> String? {
        if let block {
            switch self {
            case .connecting, .waiting: return block.sentence
            default: break
            }
        }
        return switch self {
        case .idle: nil
        case .macOffline: "\(macName) is offline"
        case .signedOut: "This device was signed out (the cmux service refused a fresh token)"
        case .connecting(let transport, let attempt):
            "\(transport.displayName) connecting · attempt \(attempt)"
        case .connected(let transport, let path, let rtt):
            ["Connected", "\(transport.displayName) \(path.displayName)", media.statusLabel, rtt.map { "\($0) ms" }]
                .compactMap { $0 }.joined(separator: " · ")
        case .waiting(let transport, _, let reason, let retryIn):
            "\(transport.displayName) failed: \(reason) · retrying in \(retryIn.components.seconds) s"
        }
    }

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    /// A dial under way or a retry waiting out its backoff, not a Mac a dial found offline.
    public var isRedialing: Bool {
        switch self {
        case .connecting: true
        case .waiting(_, _, let reason, _): reason != LinkController.reason(LinkError(code: "offline", message: ""))
        case .idle, .macOffline, .connected, .signedOut: false
        }
    }
}

extension LinkMachine {
    /// A terminal is offline when its own Mac is: the linked Mac by the
    /// link's phase, any other Mac at once (the link moved to another Mac on
    /// the account, so this one cannot reattach; live rig r13: a quit Mac's
    /// tab said "Reattaching…" for 60 s while the link served the account's
    /// other Mac).
    public static func terminalOffline(macID: String?, linkedMacID: String?, linkOffline: Bool) -> Bool {
        guard let macID, macID != linkedMacID else { return linkOffline }
        return true
    }
}

extension LinkPathKind {
    public var displayName: String {
        switch self {
        case .direct: "direct"
        case .turn: "relay (TURN)"
        case .turnTLS: "relay (TURN over TLS)"
        case .httpsRelay: "relay (cmux, HTTPS)"
        case .noPath: "no path"
        }
    }
}

extension LinkMachine {
    /// The Mac to dial: the remembered one, else the one already linked, else
    /// any, each online first. When the linked Mac goes offline and no other
    /// is online, the target stays on it: "mobile mini is offline", then a redial
    /// when it is back. (Falling back to the list's first Mac named a Mac
    /// last seen hours ago in the offline banner.)
    ///
    /// `linked` are the Macs this phone holds a connected link to: each counts as
    /// online whatever presence says. Presence is signaling, the link is peer to
    /// peer: a Mac whose signaling socket reconnects (its network changed, the
    /// service restarted its hub) reads offline for a second or two while its link
    /// is fine. Without this the focus moved to another online Mac at each such
    /// blip and back when it ended, and Chief and the pairing prompt followed it
    /// both ways, opening their channels on the other Mac each time (cellular,
    /// 2026-12-09: a second Mac saw 17 channels opened in 11 s while the focused
    /// Mac's signaling refreshed).
    public static func target(in macs: [MacDevice], remembered: String?, current: String?,
                              linked: Set<String> = []) -> MacDevice? {
        // A Mac that said why it went (it quit, it sleeps) is gone, link or no link: its link is
        // about to close, and the focus moves now as it did before links counted.
        func online(_ mac: MacDevice) -> Bool { mac.isOnline || (linked.contains(mac.id) && mac.offlineReason == nil) }
        return macs.first { $0.id == remembered && online($0) }
            ?? macs.first { $0.id == current && online($0) }
            ?? macs.first(where: online)
            ?? macs.first { $0.id == remembered }
            ?? macs.first { $0.id == current }
            ?? macs.first
    }

    /// Whether the focus must be chosen again now that `mac`'s link changed. A linked Mac keeps
    /// the focus while presence calls it offline (``target(in:remembered:current:linked:)``), so
    /// the presence event that used to move the focus has already passed when its link is then
    /// given up: the Mac really went without saying (it crashed, its network died). Without this
    /// the focus stayed on it until something else chose again. A link kept as standby
    /// (`standby`) is not given up yet: the Mac may only be slow, and the focus waits for it
    /// (two Macs on the rig, 2026-12-11: choosing again while the standby was probed moved Chief
    /// to the other Mac and back at each frozen blip).
    public static func focusFollowsPresenceAgain(_ mac: MacDevice?, linkConnected: Bool, standby: Bool) -> Bool {
        guard let mac else { return false }
        return !mac.isOnline && !linkConnected && !standby
    }

    /// The Mac Chief belongs to. Each Mac (each build) runs its own Chief with its own
    /// conversation, so Chief does not go where the focus falls: a focus that moved to another
    /// online Mac because Chief's Mac dropped off (``target(in:remembered:current:linked:)``) is
    /// not the person's choice, and following it swapped the conversation on screen for another
    /// Mac's, often one that holds nothing but its welcome (Aziz, 2026-12-13: "when my phone isnt
    /// connected to my mac for even a moment i get shown a placeholder chief conversation. I
    /// should be shown whatever is stored on disk"). Chief stays with `current` while that Mac is
    /// listed: its conversation as this phone keeps it shows until the link is back, and what is
    /// sent meanwhile waits for it.
    ///
    /// It moves to the Mac the person picked (`picked`: "Chief on" in Chief's menu, the
    /// Workspaces filter, opening one of a Mac's workspaces), and to the focus when it has no Mac
    /// yet or its Mac left the list (`listed`).
    public static func chiefMac(current: String?, picked: String?, focused: String?, listed: Set<String>) -> String? {
        if let picked, listed.contains(picked) { return picked }
        if let current, listed.contains(current) { return current }
        return focused
    }
}

// MARK: Log words

extension LinkMachine.Event {
    /// The event's name in the link log (`link event NAME ...`): a fixed word and its generation,
    /// never a reason's text.
    var logName: String {
        switch self {
        case .target(let target): target.map { "target(\($0.isOnline ? "online" : "offline"))" } ?? "target(none)"
        case .transport: "transport"
        case .relayOnly: "relayOnly"
        case .blockUDP: "blockUDP"
        case .dialSucceeded(let generation, _): "dialSucceeded(\(generation))"
        case .dialFailed(let generation, _): "dialFailed(\(generation))"
        case .networkBlocked(let generation, _): "networkBlocked(\(generation))"
        case .linkUpdated(let generation, _, _): "linkUpdated(\(generation))"
        case .mediaUpdated(let generation, _): "mediaUpdated(\(generation))"
        case .linkDropped(let generation, _): "linkDropped(\(generation))"
        case .retryDue(let generation): "retryDue(\(generation))"
        case .foreground: "foreground"
        case .open: "open"
        case .background: "background"
        case .resume: "resume"
        case .resumed: "resumed"
        case .probeFailed(let generation, _): "probeFailed(\(generation))"
        case .macSignaled: "macSignaled"
        case .macQuiet: "macQuiet"
        case .networkChanged: "networkChanged"
        case .signedOut(let generation): "signedOut(\(generation))"
        case .standbyAlive(let generation, _, _): "standbyAlive(\(generation))"
        case .standbyLost(let generation): "standbyLost(\(generation))"
        case .standbySettled(let generation): "standbySettled(\(generation))"
        }
    }

    /// Events that come many times a minute and usually change nothing: logged only when they
    /// had an effect or moved the phase.
    var isRoutine: Bool {
        switch self {
        case .target, .open, .foreground, .linkUpdated, .mediaUpdated: true
        default: false
        }
    }
}

extension LinkMachine.Effect {
    var logName: String {
        switch self {
        case .dial(let generation, _, _): "dial(\(generation))"
        case .close: "close"
        case .scheduleRetry(let generation, _): "scheduleRetry(\(generation))"
        case .probe(let generation): "probe(\(generation))"
        case .quickProbe(let generation): "quickProbe(\(generation))"
        case .keepStandby: "keepStandby"
        case .promoteStandby(let generation): "promoteStandby(\(generation))"
        case .closeStandby: "closeStandby"
        case .handOver(let generation): "handOver(\(generation))"
        }
    }
}

extension LinkMachine.Phase {
    var logName: String {
        switch self {
        case .idle: "idle"
        case .macOffline: "macOffline"
        case .connecting(_, let attempt): "connecting(\(attempt))"
        case .connected: "connected"
        case .waiting(_, let attempt, _, _): "waiting(\(attempt))"
        case .signedOut: "signedOut"
        }
    }
}
