// RFD 0051 route 2: Swift calling the Rust FFI through the checked-in uniffi binding on Linux.
// The reliability projection drives scripted transports, so it proves controller logic only; these
// tests link libcmux_mobile_link_ffi.a and cross the boundary for real: strings, a
// u64 and an async call. The surface is the 2026-11-22 FFI's: no mailbox, signer callback or async call exists there.
// Run with rust/scripts/build-linux-ffi.sh (the manifest only defines this target under its env).
import Foundation
import Testing
import CmuxMobileLinkFFI

@Suite struct LinuxLinkageTests {
    @Test func aStringComesBackFromRust() {
        // The checksum check in the binding's init already ran: a mismatched library fails here.
        #expect(!cmuxMobileVersion().isEmpty)
    }

    @Test func aU64GoesAcrossAndComesBack() {
        let delay = keepaliveBeatDelayMs(periodMs: 1000)
        #expect(delay <= 1000)
        #expect(keepaliveBeatDelayMs(periodMs: 0) <= 1)
    }

    @Test func anAsyncCallCompletesThroughRustFutures() async {
        await resetWarmState()
    }
}
