import CmuxNextPages
import Testing

/// RFD 0058: a confirm stays only before an action that can't be undone. The Cloud page's open,
/// sign-in, sign-out and billing ops run on the person's own click with no sheet; delete, spend and
/// exposure ops keep theirs, and page script alone still gets the sheet for every confirmed op.
struct PageClickRunsOpsTests {

    @Test func aClickRunOpThatIsNotConfirmedIsDropped() {
        let page = PageDescriptor(id: "cmux.test", resource: "test", namespaces: ["cmux.test."],
                                  confirmedOps: ["cmux.test.a": .custom], clickRunsOps: ["cmux.test.a", "cmux.test.b"])
        #expect(page.clickRunsOps == ["cmux.test.a"])
    }
}

/// RFD 0132: each confirm a click still meets names why it stays; ``PageDescriptor/guardlessConfirms`` is the rest.
struct PageConfirmGuardsTests {

    @Test func aConfirmWithNoGuardIsGuardlessAndAGuardOnAClickRunOpIsDropped() {
        let page = PageDescriptor(id: "cmux.test", resource: "test", namespaces: ["cmux.test."],
                                  confirmedOps: ["cmux.test.a": .custom, "cmux.test.b": .delete, "cmux.test.c": .custom],
                                  clickRunsOps: ["cmux.test.c"],
                                  confirmGuards: ["cmux.test.b": .irreversible, "cmux.test.c": .spends, "cmux.test.z": .exposes])
        #expect(page.confirmGuards == ["cmux.test.b": .irreversible])
        #expect(page.guardlessConfirms == ["cmux.test.a"])
    }
}
