import CmuxNextCloudUI
import Testing

/// The facts a failed start keeps of its machine before the delete (``CloudMachineRoute/facts(in:)``).
@Suite struct CloudMachineRouteFactsTests {
    /// The facts command's output: its stamps and the route report's line, and what was not there named.
    @Test func aMachinesFactsAreReadOffItsOutput() {
        let facts = CloudMachineRoute.facts(in: "image-stamp=vm-ee9fd501\nbake-instance-id=\ncmux-tui-version=cmux-tui 6e5f123e\n{\"ok\":false,\"agents\":{}}\n")
        #expect(facts == ["machine_image_stamp": "vm-ee9fd501", "machine_cmux_tui_version": "cmux-tui 6e5f123e", "machine_route_report": "{\"ok\":false,\"agents\":{}}"], "\(facts)")
        #expect(CloudMachineRoute.facts(in: "image-stamp=x\n")["machine_facts_unread"] != nil)
        #expect(CloudMachineRoute.factsCommand(route: "ROUTE").hasSuffix("ROUTE"))
    }
}
