/// Pure create-route and spare-warm policy for Move to Cloud.
public nonisolated struct CloudMoveCreatePolicy {
    public nonisolated init() {}
    /// Whether this move's create is the person's own gesture in this app and may go straight to
    /// `/v1/ops` as them (``CloudPersonCreate``), avoiding the relay approval round trip.
    public static func usesDirectCreate(personsOwnRun: Bool, personsAction: Bool) -> Bool {
        personsOwnRun && personsAction
    }

    /// Whether this move targets a new Cloud machine and should warm the person's spare ahead of create.
    public static func shouldWarmSpare(namedMachine: String?) -> Bool {
        namedMachine?.isEmpty ?? true
    }
}
