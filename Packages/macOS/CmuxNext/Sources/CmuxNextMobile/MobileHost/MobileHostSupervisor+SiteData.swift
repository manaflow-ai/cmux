import CmuxNextWakeups
import Foundation

/// The supervisor's site-data state: the person's default-off switch and the reads in flight.
/// It holds no cookie or storage value; each answer goes straight to the hostd that asked.
struct MobileHostSiteDataReads {
    /// `mobile.siteDataHandoff`, replayed to each hostd launch.
    var enabled = false
    /// The running hostd's launch has an exporter (``MobileHostSupervisor/Inputs/siteData``).
    var hasExporter = false
    var tasks: [UUID: Task<Void, Never>] = [:]
    var epoch: UInt64 = 0
    var readIDs: [UInt64: UUID] = [:]
    var timeouts: [UInt64: DemandTimer] = [:]
}

extension MobileHostSupervisor {
    /// The person's explicit opt-in. Defaults off, replays across hostd restarts. hostd hears it only
    /// from an app that can export site data: it lists `site-data-switch-v1` once it hears the line,
    /// on or off, so a build without an exporter must never send one.
    public func setSiteDataHandoff(enabled: Bool) {
        siteDataReads.enabled = enabled
        if !enabled { cancelSiteData() }
        guard siteDataReads.hasExporter else { return }
        process?.send(MobileHostLaunch.siteDataHandoffLine(enabled: enabled))
    }

    /// The switch for a new hostd, sent before anything else; nothing when `inputs` has no exporter.
    func sendSiteDataHandoff(to child: MobileHostProcess, inputs: Inputs) {
        guard inputs.siteData != nil else { return }
        child.send(MobileHostLaunch.siteDataHandoffLine(enabled: siteDataReads.enabled))
    }

    func cancelSiteData() {
        siteDataReads.epoch &+= 1
        siteDataReads.tasks.values.forEach { $0.cancel() }
        // Keep cancelled reads counted until they finish: an uncooperative engine must not
        // create unbounded suspended tasks across timeouts or restarts.
        siteDataReads.readIDs.removeAll()
        siteDataReads.timeouts.values.forEach { $0.cancel() }
        siteDataReads.timeouts.removeAll()
    }

    func readSiteData(_ child: MobileHostProcess, inputs: Inputs, request: MobileHostSiteDataRequest) {
        guard siteDataReads.enabled, let export = inputs.siteData,
              siteDataReads.tasks.count < 8, siteDataReads.readIDs[request.request] == nil else {
            child.send(MobileHostLaunch.siteDataFailedLine(request: request.request))
            return
        }
        let epoch = siteDataReads.epoch
        let readID = UUID()
        siteDataReads.readIDs[request.request] = readID
        let timeout = DemandTimer(owner: "MobileHostSupervisor.siteData")
        siteDataReads.timeouts[request.request] = timeout
        // A stalled engine read is refused at 4 s, inside hostd's own 5 s wait for the answer.
        timeout.schedule(after: .seconds(4)) { [weak self, weak child] in
            await self?.timeoutSiteData(request.request, readID: readID, child: child)
        }
        // task-owner: bounded by hostd's pending requests; disable, stop and restart cancel all reads.
        siteDataReads.tasks[readID] = Task {
            defer {
                siteDataReads.tasks.removeValue(forKey: readID)
                if siteDataReads.readIDs[request.request] == readID {
                    siteDataReads.readIDs.removeValue(forKey: request.request)
                    siteDataReads.timeouts.removeValue(forKey: request.request)?.cancel()
                }
            }
            do {
                let data = try await export(request)
                guard !Task.isCancelled, siteDataReads.enabled, siteDataReads.epoch == epoch,
                      siteDataReads.readIDs[request.request] == readID else { return }
                child.send(MobileHostLaunch.siteDataLine(request: request.request, data: data)
                    ?? MobileHostLaunch.siteDataFailedLine(request: request.request))
            } catch {
                guard !Task.isCancelled, siteDataReads.epoch == epoch, siteDataReads.readIDs[request.request] == readID else { return }
                child.send(MobileHostLaunch.siteDataFailedLine(request: request.request))
            }
        }
    }

    private func timeoutSiteData(_ request: UInt64, readID: UUID, child: MobileHostProcess?) {
        guard siteDataReads.readIDs[request] == readID else { return }
        siteDataReads.readIDs.removeValue(forKey: request)
        siteDataReads.tasks[readID]?.cancel()
        siteDataReads.timeouts.removeValue(forKey: request)?.cancel()
        child?.send(MobileHostLaunch.siteDataFailedLine(request: request))
    }
}
