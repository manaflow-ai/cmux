@testable import CmuxNextServer
import CmuxNextCloud
import Foundation
import Testing

/// The person opens the Mac they mean: each row says which Mac it is by the end of its id, which no machine chooses
/// for itself, and that Mac's own Settings > Devices says the same.
@MainActor struct WhichMacTests {
    private static func mac(_ id: String, _ name: String = "studio", state: JoinedMachine.State = .online, host: String? = "studio.local") -> JoinedMachine {
        JoinedMachine(id: id, name: name, state: state, platform: "macos", hostname: host)
    }

    private struct Row { var title: String, subtitle: String? }

    private func options(_ machines: [JoinedMachine], opened: Set<String> = [], status: JoinStatus? = nil, hostName: String = "laptop") -> [Row] {
        let store = JoinedMachineStore(service: { nil })
        store.finishRead(machines, ticket: store.beginRead())
        return store.openOptions(opened: opened, status: status, hostName: hostName).map { Row(title: $0.title, subtitle: $0.subtitle) }
    }

    @Test func everyRowSaysTheEndOfItsIdFirst() {
        #expect(options([Self.mac("machine_aaa111")]).map(\.subtitle) == ["…aaa111 · host: studio.local"])
        #expect(options([Self.mac("machine_aaa111", host: nil)]).map(\.subtitle) == ["…aaa111"])
    }

    /// A machine picks its own name and host name: neither can add a line, hide, or look like cmux's own words.
    @Test func aRowShowsPlainNames() throws {
        let row = try #require(options([Self.mac("machine_aaa111", "stu\u{202E}dio\n\u{200B}2", host: "x · On this Mac · …bbb222\n")]).first)
        #expect(row.title == JoinedMachine(id: "x", name: "studio 2", state: .online).openTitle)
        #expect(row.subtitle == "…aaa111 · host: xOnthisMacbbb222")
        #expect(try #require(options([Self.mac("machine_aaa111", "\u{200B}")]).first).title.contains("…aaa111"), "a name with nothing to show")
    }

    /// The end is as long as it takes to tell it from every machine of the account, also one that is off or open here.
    @Test func theEndTellsItFromEveryMachineNotOnlyTheRows() {
        let machines = [Self.mac("machine_1aaa111"), Self.mac("machine_2aaa111", state: .offline), Self.mac("machine_x33333"),
                        Self.mac("machine_zx33333", state: .revoked)]
        #expect(options(machines).compactMap(\.subtitle) == ["…1aaa111 · host: studio.local", "…x33333 · host: studio.local"])
        #expect(options([Self.mac("machine_1aaa111"), Self.mac("machine_2aaa111")], opened: ["machine_2aaa111"]).first?.subtitle == "…1aaa111 · host: studio.local")
    }

    /// A typed name counts every machine that shows it, also one that is off or hides a character in it.
    @Test func aNameTwoMachinesShowOpensNeither() {
        let twins = [Self.mac("m1", "Studio"), Self.mac("m2", "Studio\u{200B}", state: .offline)]
        #expect(MachineFileOpener<String>.reach("studio", connected: [], joined: twins, joinedByMachine: [:]) == .shared(["m1", "m2"]))
        let gone = [Self.mac("m1", "Studio"), Self.mac("m2", "Studio", state: .revoked)]
        #expect(MachineFileOpener<String>.reach("studio", connected: [], joined: gone, joinedByMachine: [:]) == .joined(gone[0]))
    }

    /// Only acpmux's own records here say "on this Mac", never a host name.
    @Test func onlyAProvenInstallIsOnThisMac() throws {
        let status = try #require(JoinStatus.parse(Data(#"{"credentialPresent":true,"machineId":"machine_own000","machineIdsHere":["machine_own000","machine_two222"]}"#.utf8)))
        let rows = options([Self.mac("machine_own000", host: "laptop.local"), Self.mac("machine_two222", host: "laptop.local"), Self.mac("machine_fake33", host: "laptop.local")],
                           status: status)
        #expect(rows.compactMap(\.subtitle).sorted() == ["…fake33 · host: laptop.local", "…two222 · \(AddMachineStrings.onThisMac) · host: laptop.local"])
    }

    /// A home moved here from another Mac names that Mac's id: it is not this Mac, and that Mac shows.
    @Test func aCopiedJoinHidesNoOtherMac() {
        let copied = JoinStatus(credentialPresent: false, machineId: "machine_aaa111")
        #expect(options([Self.mac("machine_aaa111", host: "laptop.local")], status: copied).count == 1)
        #expect(options([Self.mac("machine_aaa111", host: "laptop.local")], status: nil).isEmpty, "not read yet: the host name stands in")
    }

    /// Settings > Devices names this Mac and each other one by the same end the picker shows.
    @Test func settingsSaysTheSameEnds() async throws {
        let machines = [Self.mac("machine_own000", "laptop"), Self.mac("machine_two222", "laptop"), Self.mac("machine_off444", state: .offline),
                        Self.mac("machine_gone55", state: .revoked), JoinedMachine(id: "machine_box666", name: "box", state: .online, platform: "linux")]
        let status = JoinStatus(credentialPresent: true, machineId: "machine_own000", teamName: "Team", name: "laptop", machineIdsHere: ["machine_own000", "machine_two222"])
        var services = JoinConsentServices(status: { status }, openLine: { nil }, enabled: { true }, askShown: { true }, markAskShown: {})
        services.machines = { machines }
        let model = JoinConsentModel(services: services)
        await model.refresh()
        let data = try #require(model.pageData())
        let page = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((page["joined"] as? String)?.hasSuffix(" · …own000") == true)
        #expect(page["macs_title"] as? String == JoinConsentStrings.title(.signedInMachines))
        let rows = (page["macs"] as? [[String: String]] ?? []).map { [$0["id"], $0["name"], $0["detail"]] }
        #expect(rows == [["machine_two222", "laptop", "…two222 · \(AddMachineStrings.onThisMac) · host: studio.local"], ["machine_off444", "studio", "…off444 · host: studio.local"]])
    }

    /// A machine's name never holds the marks of cmux's own ends, nor accents enough to cover the text beside it; two names
    /// that show the same are the same name.
    @Test func aNameNeverLooksLikeAnEnd() {
        let name = { Self.mac("machine_aaa111", $0).shownName }
        #expect(name("studio · …bbb222") == "studio bbb222")
        #expect(name("studio ⋯bbb • ‥c ...d") == "studio bbb c .d")
        #expect(name("…·…") == "…aaa111", "nothing of it is left")
        #expect(name("e\u{301}\u{302}\u{303}\u{304}x") == "e\u{301}\u{302}x")
        #expect(name("\u{1EBF}\u{303}\u{304}x") == "\u{1EBF}x", "accents inside a letter count too")
        #expect(name("Tiếng Việt スタジオ・ガ 스튜디오 ខ្ញុំ") == "Tiếng Việt スタジオ・ガ 스튜디오 ខ្ញុំ")
        let twins = [Self.mac("m1", "Studio"), Self.mac("m2", "Studio…", state: .offline)]
        #expect(MachineFileOpener<String>.reach("studio", connected: [], joined: twins, joinedByMachine: [:]) == .shared(["m1", "m2"]))
    }

    /// A host name shows ASCII only: no letter of another script that looks like one.
    @Test func aHostNameIsPlainASCII() {
        #expect(options([Self.mac("machine_aaa111", host: "st\u{443}dio-1.local")]).map(\.subtitle) == ["…aaa111 · host: stdio-1.local"])
        #expect(options([Self.mac("machine_aaa111", host: "\u{661}\u{6F2}\u{5E8}")]).map(\.subtitle) == ["…aaa111"])
    }

    /// Check, Rotate Credential and Revoke… list each machine by its plain name and the end of its id.
    @Test func theActionListsSayWhichMachine() {
        let store = JoinedMachineStore(service: { nil })
        store.finishRead([Self.mac("machine_1aaa111", "stu\u{202E}dio"), Self.mac("machine_2aaa111", state: .offline), Self.mac("machine_gone55", state: .revoked)],
                         ticket: store.beginRead())
        for action in [JoinedMachineAction.rotate, .revoke] {
            let rows = store.paletteOptions(for: action).map { [$0.id, $0.title, $0.subtitle] }.sorted { ($0[0] ?? "") < ($1[0] ?? "") }
            #expect(rows == [["machine_1aaa111", "studio", "…1aaa111 · host: studio.local"], ["machine_2aaa111", "studio", "…2aaa111 · host: studio.local"]])
        }
        #expect(store.paletteOptions(for: .check).first { $0.id == "machine_gone55" }?.subtitle == "…gone55 · host: studio.local")
    }

    /// Revoke's question and the one for a program's request name one machine: its plain name and the end of its id.
    @Test func theQuestionsSayWhichMachine() {
        let machines = [Self.mac("machine_1aaa111", "stu\u{202E}dio · …2aaa111"), Self.mac("machine_2aaa111")]
        #expect(JoinedMachineAction.revokePrompt(machines[0], among: machines).title == JoinedMachineStrings.revokeTitle("\u{2068}studio 2aaa111\u{2069} (…1aaa111)"))
        #expect(JoinedMachineAction.revokePrompt(Self.mac("machine_aaa111", "\u{200B}"), among: []).title == JoinedMachineStrings.revokeTitle("…aaa111"))
        let question = machines[1].openQuestion(among: machines)
        #expect(question.title == AddMachineStrings.open("\u{2068}studio\u{2069} (…2aaa111)"))
        #expect(question.line == AddMachineStrings.programAsks("\u{2068}studio\u{2069} (…2aaa111)"))
        #expect(question.allow == AddMachineStrings.open("…2aaa111"), "a long name can cut the end off a button")
    }

    /// The end of an id that a row shows opens that machine alone; a machine that took it as its name makes it no answer.
    @Test func aTypedEndOpensOnlyItsMachine() throws {
        let real = Self.mac("machine_bbb222"), taker = Self.mac("machine_zzz999", "bbb222"), off = Self.mac("machine_0bbb222", state: .revoked)
        let reach = { (typed: String, joined: [JoinedMachine]) in MachineFileOpener<String>.reach(typed, connected: [], joined: joined, joinedByMachine: [:]) }
        for typed in ["…bbb222", "...bbb222", " …BBB222", "…\u{200B}bbb222", "bbb222"] {
            #expect(reach(typed, [real, off]) == .joined(real), "\(typed)")
            #expect(reach(typed, [taker, real]) == .shared(["machine_bbb222", "machine_zzz999"], byEnd: true), "\(typed)")
        }
        #expect(reach("…1aaa111", [Self.mac("machine_1aaa111"), Self.mac("machine_2aaa111")]) == .joined(Self.mac("machine_1aaa111")))
        #expect(reach("…aaa111", [Self.mac("machine_1aaa111"), Self.mac("machine_2aaa111")]) == .shared(["machine_1aaa111", "machine_2aaa111"], byEnd: true))
        #expect(reach("…bb222", [real]) == .unknown, "shorter than any end cmux shows")
        for typed in ["…bbb222", "...bbb222", "\u{200B}⋯bbb222"] {
            #expect(reach(typed, [taker, off]) == .unknown, "its machine is gone or not read yet: \(typed)")
        }
        #expect(reach("bbb222", [taker]) == .joined(taker), "a name typed as a name")
        #expect(reach("…bbb222", [Self.mac("machine_bbb222", "bbb222")]) == .joined(Self.mac("machine_bbb222", "bbb222")), "one machine, both ways")
        // A session that has the name, and one of the machine itself.
        let connected: [(id: String, name: String?)] = [(id: "srv-1", name: "bbb222"), (id: "signed-in-7", name: "studio")]
        #expect(MachineFileOpener<String>.reach("…bbb222", connected: connected, joined: [real], joinedByMachine: ["signed-in-7": real.id])
            == .shared(["machine_bbb222", "srv-1"], byEnd: true))
        #expect(MachineFileOpener<String>.reach("…bbb222", connected: [connected[1]], joined: [real], joinedByMachine: ["signed-in-7": real.id]) == .connected("signed-in-7"))
        let why = MachineFileOpenRefusal.shared("…bbb222", ["machine_bbb222", "machine_zzz999"], byEnd: true)
        #expect(why.code == "selector.ambiguous" && why.message?.contains("machine_bbb222, machine_zzz999") == true)
        #expect(why.message != MachineFileOpenRefusal.shared("…bbb222", ["machine_bbb222", "machine_zzz999"]).message, "it says the name is not the only match")
    }
}
