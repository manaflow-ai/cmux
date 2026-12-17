#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// Settings → Chief: Chief's settings that live with the account rather than on one Mac. For now its
/// phone number (plans/cmux-next/chief-phone-call-DESIGN.md section 5).
struct ChiefSettingsPage: View {
    let phone: ChiefPhoneModel?

    var body: some View {
        List {
            if let phone {
                Section {
                    NavigationLink(value: SettingsRoute.chiefPhone) {
                        SettingsLabel(verbatim: ChiefPhoneCopy.title, value: ChiefPhoneCopy.rowValue(phone.screen))
                    }
                    .accessibilityIdentifier("settings.chief.phone")
                } footer: {
                    Text(ChiefPhoneCopy.chiefFooter)
                }
            }
        }
        .settingsPage(LocalizedStringKey(ChiefPhoneCopy.chiefTitle))
        .task { await phone?.load() }
        .accessibilityIdentifier("settings.chief")
    }
}

/// Settings → Chief → Phone Number: the Chief's own number, the one phone allowed to call it, the Mac
/// that answers, voicemail and recent calls (design section 5; the Mac's `chiefPhone` card says the same).
struct ChiefPhonePage: View {
    let model: ChiefPhoneModel
    @State private var draft = ""
    @State private var confirmsRelease = false
    @FocusState private var fieldFocused: Bool
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            switch model.screen {
            case .loading:
                Section {
                    HStack(spacing: 10) {
                        CmuxSpinner()
                        Text(ChiefPhoneCopy.loading).foregroundStyle(theme.colors.label2)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.chiefPhone.loading")
                }
            case .failed(let problem):
                Section {
                    SettingsLabel(verbatim: ChiefPhoneCopy.failedTitle, detail: ChiefPhoneCopy.problem(problem))
                        .accessibilityIdentifier("settings.chiefPhone.failed")
                    Button {
                        Task { await model.load() }
                    } label: {
                        SettingsLabel(verbatim: ChiefPhoneCopy.tryAgain, action: "arrow.clockwise")
                    }
                    .accessibilityIdentifier("settings.chiefPhone.retry")
                }
            case .notConfigured:
                Section {
                    SettingsLabel(verbatim: ChiefPhoneCopy.notConfiguredTitle, detail: ChiefPhoneCopy.notConfiguredDetail)
                        .accessibilityIdentifier("settings.chiefPhone.notConfigured")
                }
            case .off:
                Section {
                    SettingsLabel(verbatim: ChiefPhoneCopy.title, detail: ChiefPhoneCopy.offDetail)
                    Button {
                        Task { await model.getNumber() }
                    } label: {
                        HStack {
                            SettingsLabel(verbatim: ChiefPhoneCopy.getNumber, action: "phone.badge.plus")
                            if model.busy == .getNumber {
                                Spacer()
                                CmuxSpinner()
                            }
                        }
                    }
                    .disabled(model.busy != nil)
                    .accessibilityIdentifier("settings.chiefPhone.getNumber")
                }
            case .provisioning:
                Section {
                    HStack(spacing: 10) {
                        CmuxSpinner()
                        Text(ChiefPhoneCopy.provisioning)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.chiefPhone.provisioning")
                }
            case .line(let line):
                lineSections(line)
            }
            Section {
            } footer: {
                Text(ChiefPhoneCopy.privacy)
                    .accessibilityIdentifier("settings.chiefPhone.privacy")
            }
        }
        .settingsPage(LocalizedStringKey(ChiefPhoneCopy.title))
        .refreshable { await model.load() }
        .task { await model.load() }
        // While a code is out, read again every few seconds: the page turns verified when the owner's call lands.
        .task(id: verifyingCode) {
            guard verifyingCode != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { break }
                await model.load()
            }
        }
        .confirmationDialog(ChiefPhoneCopy.releaseTitle, isPresented: $confirmsRelease, titleVisibility: .visible) {
            Button(ChiefPhoneCopy.release, role: .destructive) { Task { await model.release() } }
            Button(ChiefPhoneCopy.cancel, role: .cancel) {}
        } message: {
            Text(ChiefPhoneCopy.releaseMessage(number: lineNumber.map(ChiefPhoneNumber.display) ?? ""))
        }
        .alert(model.actionProblem.map { ChiefPhoneCopy.failedAction($0.action) } ?? "",
               isPresented: Binding(get: { model.actionProblem != nil }, set: { if !$0 { model.actionProblem = nil } }),
               presenting: model.actionProblem) { _ in
            Button(ChiefPhoneCopy.ok, role: .cancel) {}
        } message: { failed in
            Text(ChiefPhoneCopy.problem(failed.problem))
        }
        .accessibilityIdentifier("settings.chiefPhone")
    }

    private var verifyingCode: String? {
        if case .line(let line) = model.screen, case .verifying(let code, _, _) = line.owner { return code }
        return nil
    }

    private var lineNumber: String? {
        if case .line(let line) = model.screen { return line.number }
        return nil
    }

    @ViewBuilder private func lineSections(_ line: ChiefPhoneScreen.Line) -> some View {
        let shown = ChiefPhoneNumber.display(line.number)
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: shown)
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.label)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("settings.chiefPhone.number")
                HStack(spacing: 10) {
                    Button {
                        UIPasteboard.general.string = line.number
                    } label: {
                        Label(ChiefPhoneCopy.copy, systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("settings.chiefPhone.copy")
                    Button {
                        if let url = ChiefPhoneNumber.telURL(line.number) { openURL(url) }
                    } label: {
                        Label(ChiefPhoneCopy.call, systemImage: "phone.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("settings.chiefPhone.call")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding(.vertical, 6)
            Toggle(isOn: Binding(get: { line.paused }, set: { paused in Task { await model.setPaused(paused) } })) {
                SettingsLabel(verbatim: ChiefPhoneCopy.pause)
            }
            .disabled(model.busy != nil)
            .accessibilityIdentifier("settings.chiefPhone.pause")
        } header: {
            Text(ChiefPhoneCopy.numberHeader)
        } footer: {
            if line.paused { Text(ChiefPhoneCopy.pausedFooter) }
        }

        ownerSection(line.owner, number: shown)

        Section {
            Label {
                Text(line.mac == .answers ? ChiefPhoneCopy.macAnswers : ChiefPhoneCopy.macOffline)
                    .font(theme.type.rowTitle)
                    .foregroundStyle(theme.colors.label)
            } icon: {
                Image(systemName: line.mac == .answers ? "checkmark.circle.fill" : "moon.zzz.fill")
                    .foregroundStyle(line.mac == .answers ? theme.colors.success : theme.colors.label2)
            }
            .accessibilityIdentifier("settings.chiefPhone.mac")
            if line.voicemailsWaiting > 0 {
                SettingsLabel(verbatim: ChiefPhoneCopy.voicemailsWaiting, value: line.voicemailsWaiting.formatted(),
                              detail: ChiefPhoneCopy.voicemailsDetail)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.chiefPhone.voicemail")
            }
        } header: {
            Text(ChiefPhoneCopy.macHeader)
        }

        Section {
            if line.recent.isEmpty {
                Text(ChiefPhoneCopy.noCalls)
                    .foregroundStyle(theme.colors.label2)
                    .accessibilityIdentifier("settings.chiefPhone.noCalls")
            } else {
                ForEach(line.recent) { call in
                    RecentCallRow(call: call)
                }
            }
        } header: {
            Text(ChiefPhoneCopy.recentHeader)
        }

        Section {
            Button(role: .destructive) {
                confirmsRelease = true
            } label: {
                CmuxMobileGutterRow {
                    SettingsIcon("phone.down").accessibilityHidden(true)
                } content: {
                    Text(ChiefPhoneCopy.release).font(theme.type.rowTitle)
                }
                .foregroundStyle(theme.colors.danger)
            }
            .disabled(model.busy != nil)
            .accessibilityIdentifier("settings.chiefPhone.release")
        }
    }

    @ViewBuilder private func ownerSection(_ owner: ChiefPhoneScreen.OwnerStep, number: String) -> some View {
        Section {
            switch owner {
            case .needsNumber:
                HStack(spacing: 10) {
                    TextField(ChiefPhoneCopy.ownerField, text: $draft)
                        .keyboardType(.phonePad)
                        .textContentType(.telephoneNumber)
                        .focused($fieldFocused)
                        .accessibilityIdentifier("settings.chiefPhone.ownerField")
                    if model.busy == .verify {
                        CmuxSpinner()
                    } else {
                        Button(ChiefPhoneCopy.verify) {
                            fieldFocused = false
                            Task {
                                await model.verifyOwner(typed: draft)
                                if model.actionProblem == nil { draft = "" }
                            }
                        }
                        .buttonStyle(.cmuxPressFill)
                        .fontWeight(.semibold)
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || model.busy != nil)
                        .accessibilityIdentifier("settings.chiefPhone.verify")
                    }
                }
            case .verifying(let code, let expires, let masked):
                VStack(alignment: .leading, spacing: 10) {
                    Text(ChiefPhoneCopy.verifyInstruction(number: number))
                        .font(.subheadline)
                        .foregroundStyle(theme.colors.label)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: code)
                        .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                        .kerning(6)
                        .foregroundStyle(theme.colors.label)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .textSelection(.enabled)
                        .accessibilityLabel(ChiefPhoneCopy.codeLabel(code.map(String.init).joined(separator: " ")))
                        .accessibilityIdentifier("settings.chiefPhone.code")
                    HStack(spacing: 8) {
                        CmuxSpinner()
                        Text(ChiefPhoneCopy.waitingForCall).font(.footnote).foregroundStyle(theme.colors.label2)
                    }
                    if let masked {
                        Text(verbatim: masked).font(.footnote).monospacedDigit().foregroundStyle(theme.colors.label2)
                    }
                    if let expires {
                        Text(ChiefPhoneCopy.expires(at: expires.formatted(date: .omitted, time: .shortened)))
                            .font(.footnote)
                            .foregroundStyle(theme.colors.label2)
                    }
                }
                .padding(.vertical, 6)
                Button {
                    Task { await model.removeOwner() }
                } label: {
                    SettingsLabel(verbatim: ChiefPhoneCopy.cancel, action: "xmark")
                }
                .disabled(model.busy != nil)
                .accessibilityIdentifier("settings.chiefPhone.cancelVerify")
            case .verified(let masked):
                HStack {
                    SettingsLabel(verbatim: masked)
                        .monospacedDigit()
                    Spacer()
                    Label(ChiefPhoneCopy.verified, systemImage: "checkmark.seal.fill")
                        .font(.subheadline)
                        .foregroundStyle(theme.colors.success)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.chiefPhone.owner")
                Button {
                    Task { await model.removeOwner() }
                } label: {
                    SettingsLabel(verbatim: ChiefPhoneCopy.changePhone, action: "arrow.triangle.2.circlepath")
                }
                .disabled(model.busy != nil)
                .accessibilityIdentifier("settings.chiefPhone.changeOwner")
            }
        } header: {
            Text(ChiefPhoneCopy.ownerHeader)
        } footer: {
            switch owner {
            case .needsNumber: Text(ChiefPhoneCopy.ownerFooter)
            case .verifying: EmptyView()
            case .verified: Text(ChiefPhoneCopy.verifiedFooter)
            }
        }
    }
}

/// One recent call: what happened, when, and how long.
private struct RecentCallRow: View {
    let call: ChiefPhoneStatus.Call

    var body: some View {
        HStack(spacing: CmuxMobileListColumn.groupedGap) {
            SettingsIcon(symbol)
                .foregroundStyle(call.kind == .missed || call.kind == .refused ? theme.colors.danger : theme.colors.label2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(ChiefPhoneCopy.kind(call.kind)).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                if let date = call.date {
                    Text(date, format: .relative(presentation: .named))
                        .font(.footnote)
                        .foregroundStyle(theme.colors.label2)
                }
            }
            Spacer(minLength: 8)
            if call.seconds > 0 {
                Text(Duration.seconds(call.seconds).formatted(.time(pattern: .minuteSecond)))
                    .font(theme.type.rowTitle)
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.label2)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.chiefPhone.call.\(call.id)")
    }

    private var symbol: String {
        switch call.kind {
        case .answered: "phone.arrow.down.left"
        case .voicemail: "recordingtape"
        case .refused: "phone.down"
        case .missed: "phone.arrow.down.left"
        }
    }
}

/// The page's words, in every locale of the package's catalog.
enum ChiefPhoneCopy {
    /// The product's name for the assistant, as the root's other titles: not translated.
    static var chiefTitle: String { String(localized: "Chief") }
    static var chiefFooter: String {
        String(localized: "mobile.chief.footer", defaultValue: "Call Chief from your phone. It answers from your Mac, with its memory and tools.", bundle: .module)
    }
    static var title: String { String(localized: "mobile.chiefPhone.title", defaultValue: "Phone Number", bundle: .module) }
    static var loading: String { String(localized: "mobile.chiefPhone.loading", defaultValue: "Loading…", bundle: .module) }
    static var rowOff: String { String(localized: "mobile.chiefPhone.rowOff", defaultValue: "Off", bundle: .module) }
    static var rowNotSetUp: String { String(localized: "mobile.chiefPhone.rowNotSetUp", defaultValue: "Not set up", bundle: .module) }
    static var rowPaused: String { String(localized: "mobile.chiefPhone.rowPaused", defaultValue: "Paused", bundle: .module) }
    static var notConfiguredTitle: String { String(localized: "mobile.chiefPhone.notConfigured.title", defaultValue: "Calls aren’t set up", bundle: .module) }
    static var notConfiguredDetail: String {
        String(localized: "mobile.chiefPhone.notConfigured.detail", defaultValue: "Phone numbers for Chief aren’t available yet. When they are, you can get one here.", bundle: .module)
    }
    static var offDetail: String {
        String(localized: "mobile.chiefPhone.off.detail", defaultValue: "Get a phone number for Chief. Call it from your phone, and Chief answers from your Mac.", bundle: .module)
    }
    static var getNumber: String { String(localized: "mobile.chiefPhone.getNumber", defaultValue: "Get a Number", bundle: .module) }
    static var provisioning: String { String(localized: "mobile.chiefPhone.provisioning", defaultValue: "Getting your number…", bundle: .module) }
    static var numberHeader: String { String(localized: "mobile.chiefPhone.numberHeader", defaultValue: "Chief’s Number", bundle: .module) }
    static var copy: String { String(localized: "mobile.chiefPhone.copy", defaultValue: "Copy", bundle: .module) }
    static var call: String { String(localized: "mobile.chiefPhone.call", defaultValue: "Call", bundle: .module) }
    static var pause: String { String(localized: "mobile.chiefPhone.pause", defaultValue: "Pause Calls", bundle: .module) }
    static var pausedFooter: String {
        String(localized: "mobile.chiefPhone.pausedFooter", defaultValue: "While calls are paused, callers hear that Chief isn’t taking calls.", bundle: .module)
    }
    static var ownerHeader: String { String(localized: "mobile.chiefPhone.ownerHeader", defaultValue: "Your Phone", bundle: .module) }
    static var ownerField: String { String(localized: "mobile.chiefPhone.ownerField", defaultValue: "Your phone number", bundle: .module) }
    static var verify: String { String(localized: "mobile.chiefPhone.verify", defaultValue: "Verify", bundle: .module) }
    static var ownerFooter: String {
        String(localized: "mobile.chiefPhone.ownerFooter", defaultValue: "Only your phone can call Chief. Enter its number, then call Chief from it to confirm.", bundle: .module)
    }
    static func verifyInstruction(number: String) -> String {
        String(localized: "mobile.chiefPhone.verifyInstruction", defaultValue: "Call \(number) from your phone and type this code", bundle: .module)
    }
    static func codeLabel(_ spaced: String) -> String {
        String(localized: "mobile.chiefPhone.codeLabel", defaultValue: "Code \(spaced)", bundle: .module)
    }
    static var waitingForCall: String { String(localized: "mobile.chiefPhone.waitingForCall", defaultValue: "Waiting for your call…", bundle: .module) }
    static func expires(at time: String) -> String {
        String(localized: "mobile.chiefPhone.expires", defaultValue: "The code expires at \(time).", bundle: .module)
    }
    static var cancel: String { String(localized: "mobile.chiefPhone.cancel", defaultValue: "Cancel", bundle: .module) }
    static var verified: String { String(localized: "mobile.chiefPhone.verified", defaultValue: "Verified", bundle: .module) }
    static var changePhone: String { String(localized: "mobile.chiefPhone.changePhone", defaultValue: "Change Phone", bundle: .module) }
    static var verifiedFooter: String {
        String(localized: "mobile.chiefPhone.verifiedFooter", defaultValue: "Calls from any other number hear that this number only takes calls from its owner.", bundle: .module)
    }
    static var macHeader: String { String(localized: "mobile.chiefPhone.macHeader", defaultValue: "Your Mac", bundle: .module) }
    static var macAnswers: String { String(localized: "mobile.chiefPhone.macAnswers", defaultValue: "Your Mac answers calls", bundle: .module) }
    static var macOffline: String { String(localized: "mobile.chiefPhone.macOffline", defaultValue: "Mac offline: calls go to voicemail", bundle: .module) }
    static var voicemailsWaiting: String { String(localized: "mobile.chiefPhone.voicemailsWaiting", defaultValue: "Voicemails waiting", bundle: .module) }
    static var voicemailsDetail: String {
        String(localized: "mobile.chiefPhone.voicemailsDetail", defaultValue: "Chief gets them when your Mac is back.", bundle: .module)
    }
    static var recentHeader: String { String(localized: "mobile.chiefPhone.recentHeader", defaultValue: "Recent Calls", bundle: .module) }
    static var noCalls: String { String(localized: "mobile.chiefPhone.noCalls", defaultValue: "No calls yet", bundle: .module) }
    static func kind(_ kind: ChiefPhoneStatus.Call.Kind) -> String {
        switch kind {
        case .answered: String(localized: "mobile.chiefPhone.kind.answered", defaultValue: "Answered", bundle: .module)
        case .voicemail: String(localized: "mobile.chiefPhone.kind.voicemail", defaultValue: "Voicemail", bundle: .module)
        case .refused: String(localized: "mobile.chiefPhone.kind.refused", defaultValue: "Refused", bundle: .module)
        case .missed: String(localized: "mobile.chiefPhone.kind.missed", defaultValue: "Missed", bundle: .module)
        }
    }
    static var release: String { String(localized: "mobile.chiefPhone.release", defaultValue: "Release Number", bundle: .module) }
    static var releaseTitle: String { String(localized: "mobile.chiefPhone.releaseTitle", defaultValue: "Release this number?", bundle: .module) }
    static func releaseMessage(number: String) -> String {
        String(localized: "mobile.chiefPhone.releaseMessage",
               defaultValue: "Callers can’t reach Chief at \(number) anymore. Your verified phone, voicemails and recent calls are removed.",
               bundle: .module)
    }
    static var privacy: String {
        String(localized: "mobile.chiefPhone.privacy",
               defaultValue: "Calls reach only your Mac. cmux doesn’t record or keep calls; voicemails are kept until your Mac gets them.",
               bundle: .module)
    }
    static var failedTitle: String { String(localized: "mobile.chiefPhone.failedTitle", defaultValue: "Couldn’t load your number", bundle: .module) }
    static var tryAgain: String { String(localized: "mobile.chiefPhone.tryAgain", defaultValue: "Try Again", bundle: .module) }
    static var ok: String { String(localized: "OK") }

    static func problem(_ problem: ChiefPhoneProblem) -> String {
        switch problem {
        case .hasNumber: String(localized: "mobile.chiefPhone.problem.hasNumber", defaultValue: "This account already has a number.", bundle: .module)
        case .notConfigured: notConfiguredDetail
        case .rateLimited: String(localized: "mobile.chiefPhone.problem.rateLimited", defaultValue: "Too many tries. Wait a while and try again.", bundle: .module)
        case .invalidNumber:
            String(localized: "mobile.chiefPhone.problem.invalidNumber", defaultValue: "Enter your full phone number, with the country code.", bundle: .module)
        case .offline: String(localized: "mobile.chiefPhone.problem.offline", defaultValue: "You’re offline. Connect to the internet and try again.", bundle: .module)
        case .unavailable:
            String(localized: "mobile.chiefPhone.problem.unavailable", defaultValue: "The cmux service isn’t available right now. Try again in a moment.", bundle: .module)
        case .message(let text): text
        }
    }

    static func failedAction(_ action: ChiefPhoneModel.Action) -> String {
        switch action {
        case .getNumber: String(localized: "mobile.chiefPhone.failed.getNumber", defaultValue: "Couldn’t Get a Number", bundle: .module)
        case .verify: String(localized: "mobile.chiefPhone.failed.verify", defaultValue: "Couldn’t Start Verification", bundle: .module)
        case .pause: String(localized: "mobile.chiefPhone.failed.pause", defaultValue: "Couldn’t Pause Calls", bundle: .module)
        case .resume: String(localized: "mobile.chiefPhone.failed.resume", defaultValue: "Couldn’t Resume Calls", bundle: .module)
        case .release: String(localized: "mobile.chiefPhone.failed.release", defaultValue: "Couldn’t Release the Number", bundle: .module)
        case .removeOwner: String(localized: "mobile.chiefPhone.failed.removeOwner", defaultValue: "Couldn’t Remove Your Phone", bundle: .module)
        }
    }

    /// The Chief page's Phone Number row value (and the Settings root's Chief value).
    static func rowValue(_ screen: ChiefPhoneScreen) -> String? {
        switch screen {
        case .loading, .failed: nil
        case .notConfigured: rowNotSetUp
        case .off: rowOff
        case .provisioning: provisioning
        case .line(let line): line.paused ? rowPaused : ChiefPhoneNumber.display(line.number)
        }
    }
}
#endif
