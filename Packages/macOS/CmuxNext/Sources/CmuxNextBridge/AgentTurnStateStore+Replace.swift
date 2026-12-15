import CmuxNextDaemon
import Foundation

extension AgentTurnStateStore {
    /// Replaces every session of `source`'s watch with its page's; writes only what changed.
    /// Sessions another watch wrote stay as they are, and so do the `keeping` ones and the
    /// `keepingPeers` rows (by session id, then peer): a change pushed while the page's later
    /// parts were read is newer than the page. Every other peer row of such a session is the page's.
    ///
    /// Optimized for full initial watch loads and post-restart daemon reconnects (10k+ sessions on
    /// the main actor): avoids multi-set union churn, initializes brand-new sessions directly before
    /// inserting into `sessions` (zero per-property Observation mutations on unobserved records),
    /// computes wall-clock time once, and batches `workingSessions`, `stateRevision`, and
    /// `archivedChats` writes.
    public func replace(states: AgentTurnStates, lastMessages: [String: String], muted: Set<String>,
                        titles: [String: String], generatedTitles: [String: String] = [:], sessionNames: [String: String] = [:],
                        identities: [String: AgentSessionIdentity] = [:], details: [String: AgentChatDetail],
                        source: String = AgentTurnStateStore.localSource, peers: [String: [String: AgentPeerRow]] = [:], keeping: Set<String> = [],
                        keepingPeers: [String: Set<String>] = [:], only: Set<String>? = nil) {
        let own: [String]
        var ids: Set<String>
        let isListed: (String) -> Bool
        if let only {
            // A follow on an open watch: only the rows it changed are laid over the store, which
            // already holds every other row as the list has it. Re-laying all of them cost a pass
            // over every session (11k on a busy Mac, 80 to 190 ms on the main thread) per follow.
            own = only.filter { sessions[$0]?.source == source }
            ids = only
            if !keepingPeers.isEmpty { ids.formUnion(keepingPeers.keys) }
            isListed = { id in
                states[id] != nil || lastMessages[id] != nil || muted.contains(id) || titles[id] != nil
                    || generatedTitles[id] != nil || sessionNames[id] != nil || identities[id] != nil
                    || details[id] != nil || peers[id] != nil
            }
        } else {
            own = sessions.compactMap { $0.value.source == source ? $0.key : nil }
            var listed = Set<String>()
            let estimated = max(states.bySession.count, titles.count, details.count, lastMessages.count, peers.count)
            listed.reserveCapacity(estimated + own.count + keepingPeers.count)
            listed.formUnion(states.bySession.keys)
            listed.formUnion(lastMessages.keys)
            listed.formUnion(muted)
            listed.formUnion(titles.keys)
            listed.formUnion(generatedTitles.keys)
            listed.formUnion(sessionNames.keys)
            listed.formUnion(identities.keys)
            listed.formUnion(details.keys)
            listed.formUnion(peers.keys)
            ids = listed
            if !own.isEmpty { ids.formUnion(own) }
            if !keepingPeers.isEmpty { ids.formUnion(keepingPeers.keys) }
            isListed = listed.contains
        }
        if sessions.isEmpty, ids.count > 64 {
            sessions.reserveCapacity(min(ids.count, recordCap))
        }

        let nowMs = UInt64((Date().timeIntervalSince1970 * 1000).rounded())
        var workingDelta = 0
        var stateChanged = false
        var pendingArchived: [(id: String, chat: ArchivedChat?)] = []

        for id in ids {
            let kept = keeping.contains(id)
            let keptPeerNames = keepingPeers[id]
            let applyLocal = !kept && keptPeerNames == nil
            let pagePeers = peers[id]

            if let held = sessions[id] {
                writes &+= 1
                held.lastWrite = writes
                if applyLocal {
                    held.source = source
                    let newState = states[id]
                    let newDetail = details[id]
                    let newTitle = titles[id]
                    let newGeneratedTitle = generatedTitles[id]
                    let newSessionName = sessionNames[id]
                    if held.state == .working, newState != .working {
                        turnEnded(id, folder: (newDetail ?? held.detail)?.cwd)
                    }
                    if held.state != nil || newState != nil {
                        for event in AgentTimeline.chatEvents(from: held.state, held.detail, to: newState, newDetail, nowMs: nowMs) {
                            held.timeline.append(event)
                        }
                    }
                    if held.state != newState {
                        if held.state == .working { workingDelta -= 1 }
                        if newState == .working { workingDelta += 1 }
                        held.state = newState
                        stateChanged = true
                    }
                    writeFacts(held, sessionName: newSessionName, lastMessage: lastMessages[id], muted: muted.contains(id),
                               title: newTitle, generatedTitle: newGeneratedTitle, identity: identities[id], detail: newDetail)
                    let archived = Self.archivedChat(id: id, detail: newDetail, generatedTitle: newGeneratedTitle,
                                                     title: newTitle, sessionName: newSessionName, source: source)
                    if archived != nil || archivedChats.byID[id] != nil {
                        pendingArchived.append((id, archived))
                    }
                }
                if pagePeers != nil || keptPeerNames != nil || !held.peers.isEmpty {
                    var rows = pagePeers ?? [:]
                    if let keptPeerNames {
                        for name in keptPeerNames { rows[name] = held.peers[name] }
                    }
                    if held.peers != rows {
                        if held.peers.contains(where: { $0.value.state == .working && rows[$0.key]?.state != .working }) {
                            turnEnded(id, folder: (details[id] ?? held.detail)?.cwd)
                        }
                        held.peers = rows
                    }
                }
            } else if applyLocal {
                guard isListed(id) else { continue }
                writes &+= 1
                let newState = states[id]
                let newDetail = details[id]
                let newTitle = titles[id]
                let newGeneratedTitle = generatedTitles[id]
                let newSessionName = sessionNames[id]
                var timeline = AgentTimeline()
                if newState != nil {
                    for event in AgentTimeline.chatEvents(from: nil, nil, to: newState, newDetail, nowMs: nowMs) {
                        timeline.append(event)
                    }
                    if newState == .working { workingDelta += 1 }
                    stateChanged = true
                }
                let created = Session(state: newState, peers: pagePeers ?? [:], lastMessage: lastMessages[id],
                                      muted: muted.contains(id), title: newTitle, generatedTitle: newGeneratedTitle,
                                      sessionName: newSessionName, identity: identities[id], detail: newDetail,
                                      timeline: timeline, source: source, lastWrite: writes)
                sessions[id] = created
                if let signal = awaited.removeValue(forKey: id) { signal.made &+= 1 }
                let archived = Self.archivedChat(id: id, detail: newDetail, generatedTitle: newGeneratedTitle,
                                                 title: newTitle, sessionName: newSessionName, source: source)
                if archived != nil || archivedChats.byID[id] != nil {
                    pendingArchived.append((id, archived))
                }
            } else if var rows = pagePeers, !rows.isEmpty {
                // A kept peer row the store has none of stays absent: a push removed it while the page was read.
                for name in keptPeerNames ?? [] { rows[name] = nil }
                guard !rows.isEmpty else { continue }
                writes &+= 1
                let created = Session(state: nil, peers: rows, lastMessage: nil, muted: false, title: nil,
                                      generatedTitle: nil, sessionName: nil, identity: nil, detail: nil,
                                      timeline: AgentTimeline(), source: source, lastWrite: writes)
                sessions[id] = created
                if let signal = awaited.removeValue(forKey: id) { signal.made &+= 1 }
            }
        }

        if workingDelta != 0 { workingSessions += workingDelta }
        if stateChanged { stateRevision &+= 1 }
        if !pendingArchived.isEmpty { archivedChats.applyBatch(pendingArchived) }

        // A session of this watch that its whole list no longer has: acpmux dropped it.
        for id in own where !isListed(id) && !keeping.contains(id) && keepingPeers[id] == nil { sessionEnded(id) }
        if sessions.count > recordCap { dropIdleRecords() }
    }

    private static func archivedChat(id: String, detail: AgentChatDetail?, generatedTitle: String?,
                                     title: String?, sessionName: String?, source: String) -> ArchivedChat? {
        guard let detail, detail.archived else { return nil }
        return ArchivedChat(id: id, title: generatedTitle ?? title ?? sessionName ?? id, cwd: detail.cwd,
                            archivedAtMs: detail.archivedAtMs, source: source)
    }
}
