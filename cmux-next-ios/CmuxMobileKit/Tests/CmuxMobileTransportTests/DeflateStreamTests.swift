import CmuxMobileTransport
import Testing

@Suite("A terminal channel asks for one deflate stream only from a Mac that sends it")
struct DeflateStreamTests {
    @Test("A Mac that lists the capability is asked")
    func asksAListedMac() {
        #expect(DeflateStream.args(macCapabilities: ["removal-v1", DeflateStream.capability]) == ["compression": "deflate-stream"])
    }

    @Test("An older Mac, and one not heard from yet, are opened as before")
    func leavesOthersAlone() {
        #expect(DeflateStream.args(macCapabilities: ["removal-v1"]).isEmpty)
        #expect(DeflateStream.args(macCapabilities: nil).isEmpty)
    }
}
