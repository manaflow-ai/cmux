import Testing

/// Probe branch only, never merged: a suite that hangs, for the live proof that a shard names it and runs the rest.
struct ProbeNeverEndsTests {
    @Test func thisTestNeverEnds() async {
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
    }
}
