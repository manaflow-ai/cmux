// RFD 0051 route 2: Swift calling the Rust FFI through the checked-in uniffi binding on Linux.
// The reliability projection drives scripted transports, so it proves controller logic only; these
// tests link libcmux_mobile_link_ffi.a and cross the boundary for real: strings, records, enums and a
// u64. The surface is the 2026-11-22 FFI's: no mailbox, signer callback or async call exists there.
// Run with rust/scripts/build-linux-ffi.sh (the manifest only defines this target under its env).
import Foundation
import Testing
import CmuxMobileLinkFFI

@Suite struct LinuxLinkageTests {
    @Test func aStringComesBackFromRust() {
        // The checksum check in the binding's init already ran: a mismatched library fails here.
        #expect(cmuxMobileVersion() == "0.1.0")
    }

    @Test func aRecordComesBackFromRust() {
        let phone = windowLayout(width: 390, height: 844)
        let tablet = windowLayout(width: 1024, height: 1366)
        #expect(!phone.twoPane)
        #expect(tablet.unfolded)
        #expect(tablet.twoPane)
        #expect(tablet.listWidth + tablet.detailWidth <= 1024)
    }

    @Test func anEnumInARecordRoundTrips() {
        // A record holding a plain enum and an optional enum with a payload, both ways across.
        let running = MacRecoveryAttemptState(step: .mac, result: nil)
        #expect(macRecoveryTimedOut(attempt: running) == MacRecoveryAttemptState(step: .mac, result: .failed(step: .mac)))
        let connected = MacRecoveryAttemptState(step: .session, result: .connected)
        #expect(macRecoveryTimedOut(attempt: connected) == connected)
    }

    @Test func aU64ComesBackStable() {
        #expect(rowLayoutFingerprint(text: "hello") == rowLayoutFingerprint(text: "hello"))
        #expect(rowLayoutFingerprint(text: "hello") != rowLayoutFingerprint(text: "hello!"))
    }
}
