import CmuxNextCompat
import CmuxNextWakeups
import Foundation

/// Runs a kept build's own CLI once, right after it is kept, off the click.
///
/// macOS checks a bundle's code the first time it runs (the notarization and Gatekeeper
/// assessment): a NIGHTLY copied by APFS clone took 3.4 s from exec to its first line of cmux code
/// at its first launch and 0.4 s at the next (capture Mac, 2026-11-11). Going back to a kept build
/// is that first launch, with the windows already gone. Pre-warming Gatekeeper silently via
/// `/usr/bin/gktool scan` before running the copy's bundled `cmux` warms `syspolicyd`'s cache
/// without popping up CoreServicesUIAgent's "Verifying..." window and stealing focus from the
/// running app. The run is `cmux __store-schemas`: its answer is the stores the copy reads, kept
/// in its record when its Info.plist does not say.
nonisolated enum KeptWarmup {
    /// Pre-warms macOS Gatekeeper silently (`gktool scan <bundle>`) so executing code from a newly
    /// cloned or downloaded bundle hits the Gatekeeper cache instead of triggering
    /// CoreServicesUIAgent's focus-stealing "Verifying..." progress dialog. Best-effort: never
    /// weakens signature checks and never fails callers if `gktool` is missing or errors.
    @concurrent static func prewarmGatekeeper(_ bundle: URL, timeout: Duration = .seconds(30)) async {
        let gktool = URL(fileURLWithPath: "/usr/bin/gktool")
        guard FileManager.checked.isExecutableFile(atPath: gktool.path) else { return }
        let request = ProcessRequest(gktool, ["scan", bundle.path],
                                     environment: ["PATH": "/usr/bin:/bin"], timeout: timeout)
        _ = try? await AsyncProcess().run(request)
    }

    /// Silently pre-warms Gatekeeper, then probes the kept bundle's readable store schemas.
    @concurrent static func probeReadable(bundle: URL, timeout: Duration = .seconds(30)) async -> [String: Int]? {
        await prewarmGatekeeper(bundle, timeout: timeout)
        return await StoreSchemaProbe(bundle: bundle, timeout: timeout).readable()
    }

    /// `@concurrent`: the list and the record are file I/O, off the caller's actor.
    /// A build whose code does not run (its team does not check, or its CLI fails) is recorded as
    /// failed by `runningBuild`, and ``warmPending(store:log:runningBuild:running:gatekeeperScan:)``
    /// does not try it again until another build runs.
    @concurrent static func warm(store: KeptVersionStore, build: String, log: UpdateLogBuffer, runningBuild: String,
                                 running: String? = UpdateDropBack.runningTeam,
                                 gatekeeperScan: (@Sendable (URL) async -> Void)? = nil) async {
        guard let kept = store.list(teams: false).first(where: { $0.build == build }) else { return }
        // Its code runs only once its signature is this app's team (the seal makes that quick): a
        // kept bundle changed on disk never runs code as the app.
        guard let running, store.checkedTeam(of: kept) == running else {
            log.append("kept \(build): not run, its signature is not this app's")
            return failed(kept, by: runningBuild, log: log)
        }
        let started = ContinuousClock.now
        // Warm Gatekeeper silently before exec'ing the cloned bundle's CLI so syspolicyd does not
        // display CoreServicesUIAgent's "Verifying..." window and steal focus while the user works.
        if let gatekeeperScan { await gatekeeperScan(kept.bundle) } else { await prewarmGatekeeper(kept.bundle) }
        let schemas = await StoreSchemaProbe(bundle: kept.bundle).readable()
        log.append("kept \(build): first run of its code took \(ContinuousClock.now - started)")
        // An answer means its code ran. The answer stays beside the bundle. macOS can add xattrs to
        // the bundle folder at first run, which the seal ignores.
        guard let schemas else { return failed(kept, by: runningBuild, log: log) }
        let file = kept.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        guard var record = KeptRecord.read(from: file) else { return }
        record.warmed = true
        record.warmFailedBy = nil
        if kept.storeSchemas == nil { store.signSchemas(schemas, into: &record) }
        do { try record.save(to: file) } catch { log.append("kept \(build): could not record its first run: \(error)") }
    }

    /// Runs each kept build whose code has not run since it was kept: a keep made at a click, or
    /// one whose run a quit cut short (Restart to Update right after the update staged). At launch.
    @concurrent static func warmPending(store: KeptVersionStore, log: UpdateLogBuffer, runningBuild: String,
                                        running: String? = UpdateDropBack.runningTeam,
                                        gatekeeperScan: (@Sendable (URL) async -> Void)? = nil) async {
        let pending = store.list(teams: false).filter { kept in
            let record = KeptRecord.read(from: kept.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName))
            return record?.warmed != true && record?.warmFailedBy != runningBuild
        }
        for kept in pending {
            await warm(store: store, build: kept.build, log: log, runningBuild: runningBuild, running: running,
                       gatekeeperScan: gatekeeperScan)
        }
    }

    private static func failed(_ kept: KeptVersion, by runningBuild: String, log: UpdateLogBuffer) {
        let file = kept.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        var record = KeptRecord.read(from: file) ?? KeptRecord(build: kept.build)
        record.warmFailedBy = runningBuild
        do { try record.save(to: file) } catch { log.append("kept \(kept.build): could not record its failed run: \(error)") }
    }
}
