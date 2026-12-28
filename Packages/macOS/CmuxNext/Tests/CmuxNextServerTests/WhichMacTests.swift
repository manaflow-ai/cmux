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
        #expect(options([Self.mac("machine_aaa111")]).map(\.subtitle) == ["…aaa111 · studio.local"])
        #expect(options([Self.mac("machine_aaa111", host: nil)]).map(\.subtitle) == ["…aaa111"])
    }

    /// A machine picks its own name and host name: neither can add a line, hide, or look like cmux's own words.
    @Test func aRowShowsPlainNames() throws {
        let row = try #require(options([Self.mac("machine_aaa111", "stu\u{202E}dio\n\u{200B}2", host: "x · On this Mac · …bbb222\n")]).first)
        #expect(row.title == JoinedMachine(id: "x", name: "studio 2", state: .online).openTitle)
        #expect(row.subtitle == "…aaa111 · xOnthisMacbbb222")
        #expect(try #require(options([Self.mac("machine_aaa111", "\u{200B}")]).first).title.contains("…aaa111"), "a name with nothing to show")
    }

    /// The end is as long as it takes to tell it from every machine of the account, also one that is off or open here.
    @Test func theEndTellsItFromEveryMachineNotOnlyTheRows() {
        let machines = [Self.mac("machine_1aaa111"), Self.mac("machine_2aaa111", state: .offline), Self.mac("machine_x33333"),
                        Self.mac("machine_zx33333", state: .revoked)]
        #expect(options(machines).compactMap(\.subtitle) == ["…1aaa111 · studio.local", "…x33333 · studio.local"])
        #expect(options([Self.mac("machine_1aaa111"), Self.mac("machine_2aaa111")], opened: ["machine_2aaa111"]).first?.subtitle == "…1aaa111 · studio.local")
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
        #expect(rows.compactMap(\.subtitle).sorted() == ["…fake33 · laptop.local", "…two222 · \(AddMachineStrings.onThisMac) · laptop.local"])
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
        #expect(rows == [["machine_two222", "laptop", "…two222 · \(AddMachineStrings.onThisMac) · studio.local"], ["machine_off444", "studio", "…off444 · studio.local"]])
    }
}
