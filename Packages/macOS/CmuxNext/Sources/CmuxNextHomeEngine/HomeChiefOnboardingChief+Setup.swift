import CmuxNextHome; public import CmuxNextHomeModel
import Foundation

/// Meet Chief's harness setup (outputs/2026-12-09-chief-onboarding-harnesses, A Tiles): each offered harness's
/// readiness on its card, and the install and sign-in of one that is not set up, through ``ChiefOnboardingSetup``.
extension HomeChiefOnboardingChief {
    /// Reads each harness's setup again and shows it.
    @discardableResult
    public func readSetups() -> Task<Void, Never> {
        // task-owner: one readiness read; ends with its answer
        Task { [weak self] in await self?.loadSetups() }
    }

    func loadSetups() async {
        guard let setupSource else { return }
        setupReads += 1
        let mine = setupReads
        // An older answer that lands after a newer one would show a stale state.
        guard let read = await setupSource.chiefSetups(), mine == setupReads else { return }
        setups = read.reduce(into: [:]) { out, entry in
            guard let state = HomeChiefOnboardingEngine.Setup.State(rawValue: entry.value.state) else { return }
            out[entry.key] = .init(state: state, label: entry.value.label, ways: Self.ways(entry.value.ways, harness: entry.key))
        }
        show()
    }

    /// The ways the card offers, in acpmux's order: a browser or device sign-in, and a key only for a harness whose
    /// key is its own sign-in (OpenCode). A setup token and the other API keys stay in the chat's Add account.
    static func ways(_ offered: [String], harness: String) -> [String] {
        offered.filter { $0 == "browser" || $0 == "device" || ($0 == "key" && harness == HomeChiefOnboardingEngine.opencode) }
    }

    /// Installs harness `id`; a browser or device sign-in starts by itself once it is in.
    public func install(_ id: String) {
        guard let setupSource, !isWorking else { return }
        activity = .installing(id)
        show()
        // task-owner: one install, then its sign-in; Cancel ends it
        work = Task { [weak self] in
            let failure = await setupSource.chiefInstall(id)
            guard let self, !Task.isCancelled else { return }
            if let failure {
                activity = .failed(id, message: failure)
                return show()
            }
            // Installing stays on while readiness is read, so its Install button does not come back meanwhile.
            await loadSetups()
            guard !Task.isCancelled else { return }
            activity = nil
            show()
            if setups[id]?.state == .signInRequired, let way = currentWay(id), way != "key" { signIn(id) }
            if setups[id]?.state == .ready { repick(id) }
        }
    }

    /// The person picked way `way` for harness `id`.
    public func pickWay(_ id: String, _ way: String) {
        ways[id] = way
        if case .failed(let harness, _) = activity, harness == id { activity = nil }
        show()
    }

    /// Starts harness `id`'s sign-in in the way picked and waits for it.
    public func signIn(_ id: String) {
        guard let setupSource, let way = currentWay(id), way != "key", !isWorking else { return }
        activity = .signingIn(id, code: nil)
        show()
        // task-owner: one sign-in; ends when it finishes, fails or Cancel stops it
        work = Task { [weak self] in
            let start = await setupSource.chiefSignIn(id, way: way)
            // Cancel during the start: the sign-in acpmux started stops too.
            if Task.isCancelled, case .started(let login, _, _) = start { await setupSource.chiefSignInCancel(login) }
            guard let self, !Task.isCancelled else { return }
            switch start {
            case .refused:
                activity = .failed(id, message: "")
                show()
            case .started(let login, let code, let pastesCode):
                loginID = login
                if pastesCode {
                    activity = .enteringCode(id, failed: false)
                    return show()
                }
                activity = .signingIn(id, code: code)
                show()
                await finish(id, login: login, code: nil)
            }
        }
    }

    /// The person pasted `code` from harness `id`'s sign-in page.
    public func submitCode(_ id: String, _ code: String) {
        guard let login = loginID, case .enteringCode(let harness, _) = activity, harness == id else { return }
        activity = .signingIn(id, code: nil)
        show()
        // task-owner: one sign-in finish; Cancel ends it
        work = Task { [weak self] in await self?.finish(id, login: login, code: code) }
    }

    /// Waits for sign-in `login` and shows how it ended: a finish already running asks for the code again; a wrong
    /// code ends the sign-in (the CLI exits), and Try again starts a new one.
    private func finish(_ id: String, login: String, code: String?) async {
        guard let setupSource else { return }
        let signed = await setupSource.chiefSignInFinish(login, code: code)
        guard !Task.isCancelled else { return }
        if signed == nil, code != nil {
            activity = .enteringCode(id, failed: true)
            return show()
        }
        loginID = nil
        await loadSetups()
        let state = setups[id]?.state
        activity = signed == true && state != .notInstalled && state != .signInRequired ? nil : .failed(id, message: "")
        if activity == nil { repick(id) }
        show()
    }

    /// Saves `key` as harness `id`'s sign-in.
    public func saveKey(_ id: String, _ key: String) {
        guard let setupSource, !isWorking else { return }
        activity = .signingIn(id, code: nil)
        show()
        // task-owner: one key save; ends with its answer
        work = Task { [weak self] in
            let failure = await setupSource.chiefSaveKey(id, key: key)
            guard let self, !Task.isCancelled else { return }
            if let failure {
                activity = .failed(id, message: failure)
                return show()
            }
            activity = nil
            await loadSetups()
            if setups[id]?.state == .ready { repick(id) }
            show()
        }
    }

    /// Stops the install or sign-in under way.
    public func cancelSetup() {
        work?.cancel()
        work = nil
        if let login = loginID, let setupSource {
            loginID = nil
            // task-owner: one cancel; ends with its answer
            Task { await setupSource.chiefSignInCancel(login) }
        }
        activity = nil
        show()
    }

    var isWorking: Bool {
        switch activity {
        case .installing, .signingIn, .enteringCode: true
        case .failed, nil: false
        }
    }

    private func currentWay(_ id: String) -> String? {
        let offered = setups[id]?.ways ?? []
        return ways[id].flatMap { offered.contains($0) ? $0 : nil } ?? offered.first
    }

    /// Writes harness `id` again once it is set up: a pick the brain could not take before its install or
    /// sign-in takes now.
    private func repick(_ id: String) {
        guard currentHarness == id else { return }
        write(HomeChiefCardRules.harnessPick(id, shown: shown, local: source.isLocal).fields)
    }
}
