import Foundation

/// What's New after an update (cx-ncc.45, decision D1): the staged update
/// is recorded for the next build (``WhatsNewLastUpdate``) when it stages,
/// and again at the click only when its changelog changed since (its signed
/// notes load after staging). Writes run on the blocking file lane and drain
/// before shutdown so an automatic-install relaunch keeps the record durable.
extension UpdaterService {
    /// Saves a record on the blocking file lane. The shutdown behavior keeps a started save alive
    /// through the relaunch that follows an install.
    private func writeLastUpdate(_ record: WhatsNewLastUpdate) {
        guard let lastUpdates else { return }
        work.post(.userVisible, mayBlock: .files, shutdown: .blockShutdown) {
            lastUpdates.write(record)
        }
    }

    /// The update staged: record it for the build it installs.
    func recordStagedUpdate() {
        guard lastUpdates != nil, let build = stagedBuild(), let record = updateRecord(toBuild: build),
              record.changelog != recordedUpdate?.changelog || record.highlights != recordedUpdate?.highlights
                || build != recordedUpdate?.toBuild else { return }
        recordedUpdate = record
        writeLastUpdate(record)
    }

    /// The click installs: rewrite the record only when the changelog
    /// changed after staging.
    func recordBeforeInstall() {
        guard lastUpdates != nil, let recorded = recordedUpdate, let record = updateRecord(toBuild: recorded.toBuild),
              record.changelog != recorded.changelog || record.highlights != recorded.highlights else { return }
        recordedUpdate = record
        writeLastUpdate(record)
    }

    /// An automatic install starts: queue the record before the relaunch may follow at once.
    func recordForAutomaticInstall() {
        guard lastUpdates != nil, let build = stagedBuild(), let record = updateRecord(toBuild: build) else { return }
        recordedUpdate = record
        writeLastUpdate(record)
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
