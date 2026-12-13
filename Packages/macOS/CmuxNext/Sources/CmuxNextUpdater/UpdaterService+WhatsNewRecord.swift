import Foundation

/// What's New after an update (cx-ncc.45, decision D1): the staged update
/// is recorded for the next build (``WhatsNewLastUpdate``) when it stages,
/// and again at the click only when its changelog changed since (its signed
/// notes load after staging). The staging write is synchronous because the
/// automatic-install preflight can immediately write a newer record and
/// relaunch the app.
extension UpdaterService {
    /// The update staged: record it for the build it installs.
    func recordStagedUpdate() {
        guard let lastUpdates, let build = stagedBuild(), let record = updateRecord(toBuild: build),
              record.changelog != recordedUpdate?.changelog || record.highlights != recordedUpdate?.highlights
                || build != recordedUpdate?.toBuild else { return }
        recordedUpdate = record
        // concurrency-allow: one ~1 KB atomic write per staged update, before an automatic install can relaunch.
        lastUpdates.write(record)
    }

    /// The click installs: rewrite the record only when the changelog
    /// changed after staging. Synchronous: the process ends soon after.
    func recordBeforeInstall() {
        guard let lastUpdates, let recorded = recordedUpdate, let record = updateRecord(toBuild: recorded.toBuild),
              record.changelog != recorded.changelog || record.highlights != recorded.highlights else { return }
        recordedUpdate = record
        // concurrency-allow: at most one ~1 KB atomic write per update, at the click, only when the notes changed after staging.
        lastUpdates.write(record)
    }

    /// An automatic install starts: record the update now, synchronously, since the relaunch
    /// may follow at once and this install never staged as ready.
    func recordForAutomaticInstall() {
        guard let lastUpdates, let build = stagedBuild(), let record = updateRecord(toBuild: build) else { return }
        recordedUpdate = record
        // concurrency-allow: one ~1 KB atomic write per update, when a nightly installs by itself.
        lastUpdates.write(record)
    }

    private func updateRecord(toBuild: String) -> WhatsNewLastUpdate? {
        // No changelog lines still records the update: the card then says
        // only which version it updated to.
        let changelog = stagedChangelog ?? UpdateChangelog(version: stagedVersion ?? toBuild, date: nil, lines: [])
        return WhatsNewLastUpdate(fromVersion: identity.shortVersion, fromBuild: identity.build,
                                  toVersion: stagedVersion ?? changelog.version ?? toBuild, toBuild: toBuild,
                                  stagedAt: now(), changelog: changelog, highlights: stagedHighlights)
    }
}

extension UpdaterService {
    /// "See What's New" on the "cmux Updated!" card (the React card,
    /// cx-urd.61.2): the changelog page for the span this update crossed,
    /// and the update counts as seen (the card goes; only the card's x,
    /// ``WhatsNewCenter/dismissUpdated()``, clears ``WhatsNewCenter/lastUpdate``).
    /// A row of the card's list passes its change as `focus`: the page scrolls to it.
    @discardableResult
    public func openWhatsNewForLastUpdate(focus: ChangelogFocus? = nil) -> Bool {
        let span = whatsNew.lastUpdate.map { ($0.fromVersion, $0.toVersion) }
        whatsNew.markUpdateSeen()
        if let span, let open = openChangelogSpan { return open(span.0, span.1, focus) }
        return openChangelog?() ?? false
    }
}
