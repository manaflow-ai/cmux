import CmuxNextHomeModel
import Foundation

/// The Chief card's and profile's decisions, asked of Rust's `chief_settings` card ops
/// (cmux-home-rules `chief_settings/card.rs`): which items a picker shows and selects, what one pick
/// writes, the name field's commit, the Primary switch and the profile's Computer tab. The views keep
/// their AppKit controls and their localized words.
nonisolated enum HomeChiefCardRules {
    /// Engine fields to write in one set: a value sets the field, nil clears it.
    typealias Fields = [String: String?]

    struct Pick: Codable {
        var value: String
        var title: String
    }

    // MARK: Engine picks

    private struct PickRequest: Encodable {
        var value: String?
        var shown: HomeChiefSnapshotWire?
        var local = false
        var strings = HomeChiefRuleStrings()
    }

    struct HarnessPick: Decodable {
        var fields: [String: String?]
        /// The official harness to check first; nil writes at once.
        var check: String?
    }

    static func keepsHarness(_ value: String?, shown: HomeChiefSnapshot?) -> Bool {
        (try? HomeRules.call("chief_settings.keepsHarness", PickRequest(value: value, shown: shown.map(HomeChiefSnapshotWire.init)))) ?? false
    }

    static func harnessPick(_ value: String?, shown: HomeChiefSnapshot?, local: Bool) -> HarnessPick {
        (try? HomeRules.call("chief_settings.harnessPick",
                             PickRequest(value: value, shown: shown.map(HomeChiefSnapshotWire.init), local: local)))
            ?? HarnessPick(fields: ["harness": value], check: nil)
    }

    static func modelPick(_ value: String?, shown: HomeChiefSnapshot?) -> Fields {
        (try? HomeRules.call("chief_settings.modelPick", PickRequest(value: value, shown: shown.map(HomeChiefSnapshotWire.init))))
            ?? ["model": value]
    }

    // MARK: Pickers

    private struct PopupRequest: Encodable {
        var values: [Pick]
        var current: String?
        var currentTitle: String?
        var standing: String?
    }

    struct PopupItem: Decodable {
        var value: String
        var title: String
        var toolTip: String?
    }

    struct Popup: Decodable {
        var items: [PopupItem]
        /// The index with a "Default" item at 0 (the rules from before the standing values).
        var selected: Int
        /// The index in `items` alone: the current value, else `standing`, else 0. Nil from a pinned
        /// FFI older than it, whose pickers still head the list with "Default".
        var selectedItem: Int?
    }

    /// - Parameter standing: the row that stands for what runs while nothing is chosen
    ///   (``HomeChiefEngineTitles/standingModel``).
    static func popupItems(_ values: [(value: String, title: String)], current: String?, currentTitle: String?,
                           standing: String? = nil) -> Popup {
        let request = PopupRequest(values: values.map { Pick(value: $0.value, title: $0.title) }, current: current,
                                   currentTitle: currentTitle, standing: standing)
        return (try? HomeRules.call("chief_settings.popupItems", request)) ?? Popup(items: [], selected: 0)
    }

    // MARK: Computer picker

    private struct Machine: Encodable {
        var id: String
        var title: String
    }

    private struct ComputerWords: Encodable {
        var thisMac = HomeEngineStrings.computerThisMac
        var own = HomeEngineStrings.computerOwn
        var new = HomeEngineStrings.computerNew
    }

    private struct ComputerRequest: Encodable {
        var computer: String?
        var machines: [Machine]
        var words = ComputerWords()
    }

    struct ComputerItem: Decodable {
        /// `item` or `separator`.
        var kind: String
        var title: String?
        var target: String?
        var new: Bool?
    }

    struct ComputerPicker: Decodable {
        var items: [ComputerItem]
        var selected: Int
        var cloud: Bool
    }

    static func computerItems(_ computer: String?, machines: [HomeChiefCloudComputer]) -> ComputerPicker {
        let request = ComputerRequest(computer: computer, machines: machines.map { Machine(id: $0.id, title: $0.title) })
        return (try? HomeRules.call("chief_settings.computerItems", request))
            ?? ComputerPicker(items: [ComputerItem(kind: "item", title: HomeEngineStrings.computerThisMac)], selected: 0, cloud: computer != nil)
    }

    // MARK: Name and Primary

    private struct NameRequest: Encodable {
        var text: String
        var fieldName: String
        var shownName: String
    }

    struct NameCommit: Decodable {
        var show: String
        var rename: String?
    }

    static func nameCommit(_ text: String, fieldName: String, shownName: String) -> NameCommit {
        (try? HomeRules.call("chief_settings.nameCommit", NameRequest(text: text, fieldName: fieldName, shownName: shownName)))
            ?? NameCommit(show: shownName, rename: nil)
    }

    private struct PrimaryRequest: Encodable {
        var primary: Bool?
    }

    struct PrimaryRow: Decodable {
        var hidden: Bool
        var on: Bool
        var enabled: Bool
    }

    static func primaryRow(_ primary: Bool?) -> PrimaryRow {
        (try? HomeRules.call("chief_settings.primaryRow", PrimaryRequest(primary: primary)))
            ?? PrimaryRow(hidden: primary == nil, on: false, enabled: false)
    }

    // MARK: Profile Computer tab

    private struct GateRequest: Encodable {
        var paid: Bool
        var cloudChief: Bool
        var hasComputer: Bool
        var machine: Bool
        var setsUp: Bool
        var planUnreadable: Bool
    }

    static func profileGate(paid: Bool, cloudChief: Bool, hasComputer: Bool, machine: Bool, setsUp: Bool,
                            planUnreadable: Bool) -> HomeChiefProfileView.Gate? {
        let request = GateRequest(paid: paid, cloudChief: cloudChief, hasComputer: hasComputer, machine: machine, setsUp: setsUp,
                                  planUnreadable: planUnreadable)
        do {
            let gate: HomeChiefProfileView.Gate? = try HomeRules.call("chief_settings.profileGate", request)
            return gate
        } catch {
            // Rules that cannot answer keep the tab closed, as an unpaid account sees it.
            return .paywall
        }
    }

    struct GateState: Encodable {
        var gate: HomeChiefProfileView.Gate?
        var popover: Bool
        var computerTab: Bool
        var provisionAsk: HomeChiefProfileView.ProvisionAsk
        var provisioning: Bool
        var provisionFailed: Bool
        var offersSetUp: Bool
    }

    /// The note's words (``HomeChiefProfileView`` says them with the Chief's name).
    enum GateLabel: String, Decodable {
        case paywall, needsCloudChief, needsCloudOrMachine, provisioning, notOnServer, localLimit, provisionFailed, provisionNote,
             notSetUp, onMachine, planUnreadable
    }

    enum GateButton: String, Decodable {
        case upgrade, move, provision, retryPlan
    }

    struct GateNote: Decodable {
        var label: GateLabel?
        var button: GateButton?
        var buttonHidden: Bool?
        var moveHidden: Bool
        var defaultButton: Bool
    }

    static func gateNote(_ state: GateState) -> GateNote {
        (try? HomeRules.call("chief_settings.gateNote", state))
            ?? GateNote(label: nil, button: nil, buttonHidden: nil, moveHidden: true, defaultButton: false)
    }

    struct ControlState: Encodable {
        var gate: HomeChiefProfileView.Gate?
        var hasControl: Bool
        var barLine: Bool
        var computerTab: Bool
        var personDrives: Bool
        var givingBack: Bool
        var canSend: Bool
        var open: Bool
    }

    struct ProfileControl: Decodable {
        var barHidden: Bool
        var takesInput: Bool
    }

    static func profileControl(_ state: ControlState) -> ProfileControl {
        (try? HomeRules.call("chief_settings.profileControl", state)) ?? ProfileControl(barHidden: true, takesInput: false)
    }
}
