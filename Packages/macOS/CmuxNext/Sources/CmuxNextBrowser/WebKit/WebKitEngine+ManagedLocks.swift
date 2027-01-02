import Foundation

extension WebKitEngine {
    /// The pages already open answer to locks that just changed: a page the organization now blocks
    /// loads again, which shows why instead, and so does one loaded past its certificate warning.
    public func managedLocksChanged() {
        let locks = stores.managedLocks
        let past = locks.refusesCertificateBypass ? certificateExceptions : [:]
        for (profile, hosts) in past {
            for host in hosts { forgetCertificateException(host: host, profile: profile) }
        }
        for tab in openWebKitTabs {
            guard let url = tab.state.url else { continue }
            if locks.origins.blocks(url) || past[tab.profileID]?.contains(url.host() ?? "") == true { tab.reload() }
        }
    }
}
