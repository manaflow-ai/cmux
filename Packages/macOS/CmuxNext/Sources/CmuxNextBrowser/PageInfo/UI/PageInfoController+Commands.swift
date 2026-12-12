import AppKit
import CmuxNextDesign
import os

private let pageInfoLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "browser.page-info")

extension PageInfoController {
    /// Commands that change or open site state.
    func performSiteCommand(_ command: PageInfoCommand) {
        guard let tab else { return }
        let site = PageInfoSite(state: tab.state)
        switch command {
        case .setPermission(let kind, let setting):
            guard let origin = site.origin, let store, let provider else { return }
            store.set(setting, kind, for: origin)
            provider.pageInfoActivity.recordChange(kind)
            model.needsReload = true
            Task { await provider.pageInfoDidChange(kind, to: setting, origin: origin) }
            refreshPermissions()
        case .resetPermissions:
            guard let origin = site.origin, let store, let provider else { return }
            let changed = Set(model.permissions.filter { !$0.isDefault }.map(\.kind))
            store.reset(origin: origin)
            provider.pageInfoActivity.recordChanges(changed)
            model.needsReload = !changed.isEmpty || model.needsReload
            // Chromium remembers its own prompt answers: set those back too.
            Task { for kind in changed { await provider.pageInfoDidChange(kind, to: kind.defaultSetting, origin: origin) } }
            refreshPermissions()
        case .showCertificate:
            showCertificate(site: site)
        case .siteSettings:
            guard let origin = site.origin, let store, let provider else { return }
            close()
            windows.showSiteSettings(origin: origin, site: site, store: store, provider: provider, send: { [weak self] in self?.send($0) })
        case .manageSiteData:
            guard let provider else { return }
            // Managing the site's data can change its counts: the next opening waits for the engine.
            siteDataMemory.forget(site)
            close()
            windows.showSiteData(site: site, provider: provider, send: { [weak self] in self?.send($0) })
        case .deleteSiteData(let domain):
            guard let provider else { return }
            siteDataMemory.forget(site)
            let host = site.host
            model.siteDataDeleteFailure = nil
            Task { [weak self] in
                let targets: [String]
                if let domain {
                    targets = [domain]
                } else {
                    targets = await provider.pageInfoSiteData(pageHost: host).entries.map(\.domain)
                }
                do throws(PageInfoSiteDataDeleteError) {
                    try await provider.pageInfoDeleteSiteData(domains: targets + (host.map { [$0] } ?? []))
                } catch {
                    self?.siteDataDeleteFailed(error, domains: targets)
                }
                self?.reloadSiteData()
            }
        case .aboutThisPage:
            guard let url = model.aboutThisPageURL ?? PageInfoModel.aboutURL(for: site) else { return }
            close()
            tab.delegate?.browserTab(tab, didRequest: .openURL(url, .foregroundTab))
        case .reenableCertificateWarnings:
            guard let revoking = tab as? any BrowserCertificateWarningRevoking else { return }
            close()
            // The notice says what was turned on: Chromium clears every site of the profile.
            let notice = PageInfoStrings.certificateWarningsOnAgain(revoking.certificateWarningScope)
            Task {
                guard await revoking.turnOnCertificateWarnings() else { return }
                tab.delegate?.browserTab(tab, didRequest: .notice(notice))
            }
        case .setDarkPage(let on):
            guard let url = tab.state.url, let host = DarkPagesPolicy.eligibleHost(for: url),
                  let darkPages = tab.darkPagesStore,
                  !tab.isAgentDriven, !darkPages.isAgentTab(tab.id) else { return }
            darkPages.set(on ? .on : nil, host: host, profile: tab.profileID)
            darkPages.recordStatus(on ? .on : (darkPages.isKnownDarkSite(host) ? .own : .off), host: host, profile: tab.profileID)
            refreshPermissions()
        case .show, .close, .reload:
            break
        }
    }

    /// Site settings of `origin` (any site of this tab's profile, such as
    /// one whose automatic downloads were blocked), from outside the bubble.
    public func showSiteSettings(origin: String) {
        guard !isRetired, let store, let provider, let url = URL(string: origin) else { return }
        close()
        let site = PageInfoSite(url: url, security: url.scheme == "https" ? .secure : .insecure)
        windows.showSiteSettings(origin: origin, site: site, store: store, provider: provider, send: { [weak self] in self?.send($0) })
    }

    private func showCertificate(site: PageInfoSite) {
        guard let provider else { return }
        close()
        let failure = provider.pageInfoActivity.failedCertificateReason
        certificateTask?.cancel()
        // task-owner: the certificate viewer request; retirement cancels it and prevents late presentation
        certificateTask = Task { [weak self] in
            let chain = await provider.pageInfoCertificateChain().compactMap { try? PageInfoCertificate(der: $0) }
            guard !Task.isCancelled, let self, !self.isRetired else { return }
            self.windows.showCertificate(chain, site: site, failure: failure)
        }
    }

    // MARK: Live data

    /// Keeps the rows current while the bubble is open, and closes it when
    /// the page navigates.
    func startObserving() {
        observation?.cancel()
        observation = ObservationLoop { [weak self] in
            guard let self, let tab = self.tab else { return }
            if tab.state.url != self.openedURL {
                Task { @MainActor [weak self] in self?.close() }
                return
            }
            self.refreshPermissions()
        }
    }

    func refreshPermissions() {
        if let tab {
            let site = PageInfoSite(state: tab.state)
            if site != model.site { model.site = site }
        }
        let darkChanged = refreshDarkPage()
        guard let provider, let store, let origin = model.site.origin else {
            let permsChanged = !model.permissions.isEmpty
            if permsChanged { model.permissions = [] }
            if (permsChanged || darkChanged), isShown { render() }
            return
        }
        let activity = provider.pageInfoActivity
        let rows = PageInfoPermissionList.rows(
            supported: provider.supportedSitePermissions,
            decisions: store.decisions[origin] ?? [:],
            live: livePermissions,
            requested: activity.requested,
            inUse: provider.pageInfoInUse.union(activity.inUse),
            changedSinceLoad: activity.changedSinceLoad
        )
        model.supported = provider.supportedSitePermissions
        model.certificateFailure = activity.failedCertificateReason
        let revoking = tab as? any BrowserCertificateWarningRevoking
        let warningsOff = revoking?.certificateWarningsTurnedOff ?? false
        let scope = revoking?.certificateWarningScope ?? .site
        if warningsOff != model.certificateWarningsOff || scope != model.certificateWarningScope {
            model.certificateWarningsOff = warningsOff
            model.certificateWarningScope = scope
            if isShown, model.page == .security { render() }
        }
        if rows != model.permissions || darkChanged {
            model.permissions = rows
            if isShown { render() }
        }
    }

    private func refreshDarkPage() -> Bool {
        let showsDarkPage: Bool
        let darkPageOn: Bool
        let darkPageStatus: DarkPageStatus
        if let tab, let darkPages = tab.darkPagesStore {
            _ = darkPages.revision
            if !tab.isAgentDriven, !darkPages.isAgentTab(tab.id),
               let url = tab.state.url, let host = DarkPagesPolicy.eligibleHost(for: url) {
                showsDarkPage = true
                darkPageStatus = darkPages.status(host: host, profile: tab.profileID)
                darkPageOn = darkPages.choice(host: host, profile: tab.profileID) == .on && darkPageStatus != .own
            } else {
                showsDarkPage = false
                darkPageOn = false
                darkPageStatus = .off
            }
        } else {
            showsDarkPage = false
            darkPageOn = false
            darkPageStatus = .off
        }
        let changed = showsDarkPage != model.showsDarkPage
            || darkPageOn != model.darkPageOn
            || darkPageStatus != model.darkPageStatus
        if changed {
            model.showsDarkPage = showsDarkPage
            model.darkPageOn = darkPageOn
            model.darkPageStatus = darkPageStatus
        }
        return changed
    }

    /// Certificates, site data and the engine's own permission values load
    /// off the click; the bubble renders as each arrives.
    func loadAsyncData() {
        loadTask?.cancel()
        guard let provider else { return }
        let origin = model.site.origin
        let host = model.site.host
        livePermissions = [:]
        loadTask = Task { [weak self] in
            if let origin {
                let live = await provider.pageInfoLivePermissions(origin: origin)
                guard !Task.isCancelled, let self else { return }
                self.livePermissions = live
                self.refreshPermissions()
            }
            let chain = await provider.pageInfoCertificateChain()
            guard !Task.isCancelled, let self else { return }
            self.model.certificates = chain.compactMap { try? PageInfoCertificate(der: $0) }
            if self.isShown, self.model.page == .security { self.render() }
            let data = await provider.pageInfoSiteData(pageHost: host)
            guard !Task.isCancelled else { return }
            self.model.siteData = data
            self.siteDataMemory.remember(data, for: self.model.site)
            if self.isShown, self.model.page == .cookies { self.render() }
        }
    }

    /// "Delete site data" left data behind: logged with the reason, and said plainly where the person
    /// looks, in the cookies page's counts line while the bubble is open, else as the tab's notice (the
    /// Site data and Site settings windows, which delete with the bubble closed).
    func siteDataDeleteFailed(_ error: PageInfoSiteDataDeleteError, domains: [String]) {
        pageInfoLogger.error("""
        delete site data failed for \(domains.count, privacy: .public) sites: \(error.reason, privacy: .public)
        """)
        model.siteDataDeleteFailure = error
        guard let tab else { return }
        if isShown {
            if model.page == .cookies { render() }
        } else {
            tab.delegate?.browserTab(tab, didRequest: .notice(PageInfoStrings.deleteSiteDataFailed(error.reason)))
        }
    }

    func reloadSiteData() {
        guard let provider else { return }
        let host = model.site.host
        Task { [weak self] in
            let data = await provider.pageInfoSiteData(pageHost: host)
            guard let self else { return }
            self.model.siteData = data
            self.windows.siteDataChanged(data)
            guard self.isShown else { return }
            self.siteDataMemory.remember(data, for: self.model.site)
            if self.model.page == .cookies { self.render() }
        }
    }
}

extension PageInfoModel {
    static func aboutURL(for site: PageInfoSite) -> URL? {
        let model = PageInfoModel()
        model.site = site
        return model.aboutThisPageURL
    }
}
