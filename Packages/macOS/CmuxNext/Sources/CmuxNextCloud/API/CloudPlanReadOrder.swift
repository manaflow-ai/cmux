/// Which `cloud.plan.get` answers land. Each machine list asks for the plan again, so on an account
/// whose list refreshes often (a change stream, many machines) a newer read is nearly always in
/// flight. Keeping only the newest *asked* read then dropped every answer: the Cloud MVP readback
/// (run 46388784392) saw the server answer plan pro while the app held plan_id nil with no read
/// error, and New Tab showed no Runs On control. An answer lands unless a newer one already
/// landed, so a late older answer never replaces a newer one, and a stream of reads still lands.
public struct CloudPlanReadOrder {
    private var asked = 0
    private var landed = 0

    public init() {}

    /// A new read's turn.
    public mutating func ask() -> Int { asked += 1; return asked }

    /// Whether read `turn`'s answer lands (and records it): false once a newer answer landed.
    public mutating func land(_ turn: Int) -> Bool {
        guard turn > landed else { return false }
        landed = turn
        return true
    }

    /// Whether read `turn`'s failure is the news: only while no newer answer has landed.
    public func mayFail(_ turn: Int) -> Bool { turn > landed }
}
