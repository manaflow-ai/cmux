import CoreGraphics

// ROWS THAT TRADE PLACES: one change of the list moves every row on one spring from one begin time. Rows that only
// shift (an insert above them, a slot closing) keep their order and never overlap. A row that changes its place in
// the order (a workspace whose chat's turn changed goes to the top of its list, a re-sort, a move) slides through
// the rows between its old slot and its new one, and both draw in the same pixels while it does. Which of the two
// is on top is decided here, for every such pair: the row that travels farther passes over the other, so the one
// row a person follows with the eye stays whole and the rows it passes go under it (`RowMotion.passOver` raises
// each mover and gives it an opaque ground for the move).

/// The rows one move of the list takes across other rows.
nonisolated struct SidebarRowCrossings: Equatable, Sendable {
    /// One row of the move: where its top was and where it ends, in list coordinates.
    struct Slot: Equatable, Sendable {
        var was: CGFloat
        var now: CGFloat

        var travel: CGFloat { abs(now - was) }
        var goesUp: Bool { now < was }
    }

    /// The rows that pass over another row, as indices into the slots given: of two rows that trade places, the one
    /// that travels farther (the one going up when both travel the same distance). The nearest traveller comes
    /// first and the farthest last, so raising them in this order leaves the farthest on top of every row it passes.
    private(set) var movers: [Int] = []
    /// How many pairs of rows trade places.
    private(set) var pairs = 0

    init(_ slots: [Slot]) {
        // In the order the rows end in. Most changes keep every row's order (the rows only shift): one pass says so.
        let order = slots.indices.sorted { slots[$0].now < slots[$1].now }
        var lead = -CGFloat.infinity
        var leads: [CGFloat] = []
        leads.reserveCapacity(order.count)
        for index in order {
            leads.append(lead)
            lead = max(lead, slots[index].was)
        }
        // A row trades places with one that ends above it and was below it, or ends below it and was above it.
        var trail = CGFloat.infinity
        var traded: [Int] = []
        for place in order.indices.reversed() {
            let was = slots[order[place]].was
            if was < leads[place] || was > trail { traded.append(order[place]) }
            trail = min(trail, was)
        }
        guard !traded.isEmpty else { return }
        traded.reverse()
        var passing: Set<Int> = []
        for (place, upper) in traded.enumerated() {
            for lower in traded[(place + 1)...] where slots[upper].was > slots[lower].was {
                pairs += 1
                // `upper` ends above `lower` and was below it: it is the one going up, and takes a tie.
                passing.insert(slots[upper].travel >= slots[lower].travel ? upper : lower)
            }
        }
        movers = passing.sorted { first, second in
            let a = slots[first], b = slots[second]
            if a.travel != b.travel { return a.travel < b.travel }
            if a.goesUp != b.goesUp { return b.goesUp }
            return first < second
        }
    }
}
