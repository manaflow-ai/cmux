#if os(iOS)
import CmuxMobileModel
import CmuxMobileTransport

/// Settings → Transport → Connection and the DEV link overlay: each connected Mac's link report,
/// read about once a second only while one of them is on screen (`AppStore.followLinkReports`).
extension LiveCoordinator {
    /// Lets the store read the reports (`AppStore.readLinkReports`).
    func serveLinkReports() {
        store.readLinkReports = { [weak self] in self?.readLinkReports() }
    }

    /// Every connected Mac's report now. A Mac without a connected link has none, so a Mac that
    /// drops, goes or is forgotten leaves the list on the next read.
    func readLinkReports() {
        var reports: [String: MacLinkReport] = [:]
        for (macID, session) in sessions where !macID.isEmpty {
            guard case .connected = session.link.phase, let reading = session.currentLink?.linkReading else { continue }
            reports[macID] = MacLinkReport(reading)
        }
        if store.macLinkReport != reports { store.macLinkReport = reports }
    }
}
#endif

import CmuxMobileModel
import CmuxMobileTransport

extension MacLinkReport {
    /// The report the Rust link gave, as the app shows it. A path name this build does not know
    /// reads as no path rather than a wrong one.
    public init(_ reading: LinkReading) {
        self.init(
            transport: reading.transport, path: Path(rawValue: reading.path) ?? .none,
            localCandidate: reading.localCandidate, remoteCandidate: reading.remoteCandidate,
            rttMillis: reading.rttMillis, rttP50Millis: reading.rttP50Millis,
            echoMillis: reading.echoMillis, echoP50Millis: reading.echoP50Millis, echoSamples: reading.echoSamples,
            sendBytesPerSecond: reading.sendBytesPerSecond, receiveBytesPerSecond: reading.receiveBytesPerSecond
        )
    }
}
