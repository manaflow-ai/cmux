extension SidebarRowFeed {
    /// Maps one row from its store; runs on the main actor (the feed and its callers are main-actor). A row in a
    /// batch (``SidebarRowBatch``, the sidebar row face) maps in two steps around its batch's one call: `stage` adds
    /// it and gives its slot, `finish` reads the reply's slot into the row. Every row the feed maps in one turn (a
    /// pass's new rows, a flush's dirty ones) stages, each batch runs once, then the rows finish.
    public struct Make {
        /// The batch the row maps in; nil: `finish` maps it alone.
        public let batch: (any SidebarRowBatch)?
        let stage: () -> Int
        let finish: (Int) -> SidebarWorkspace

        /// A row mapped alone, with no batch.
        public init(_ map: @escaping () -> SidebarWorkspace) {
            batch = nil
            stage = { 0 }
            finish = { _ in map() }
        }

        /// A row of `batch`: `stage` adds it and returns its slot, `finish` maps it from the reply's slot.
        public init(batch: any SidebarRowBatch, stage: @escaping () -> Int, finish: @escaping (Int) -> SidebarWorkspace) {
            self.batch = batch
            self.stage = stage
            self.finish = finish
        }

        /// This make with `transform` run on its row (in the finish step, so what it reads is the row's to observe).
        public func then(_ transform: @escaping (SidebarWorkspace) -> SidebarWorkspace) -> Self {
            let stage = stage, finish = finish
            guard let batch else { return Self { transform(finish(stage())) } }
            return Self(batch: batch, stage: stage, finish: { transform(finish($0)) })
        }

        /// The row now, in a batch of one; nil when its batch could not run.
        public func callAsFunction() -> SidebarWorkspace? { Self.rows([self]).first ?? nil }

        /// The rows of `makes` in order: each batch begun, its rows staged, run once, then its rows finished, one
        /// batch at a time (batches may share buffers). Nil for a row whose batch could not run. `observing` runs each
        /// row's stage and finish (the feed observes each under the row's own observation).
        public static func rows(_ makes: [Self], observing: (Int, () -> Void) -> Void = { _, body in body() }) -> [SidebarWorkspace?] {
            SidebarPerfCounters.add(.rowsMade, makes.count)
            var rows = [SidebarWorkspace?](repeating: nil, count: makes.count)
            var batches: [(batch: any SidebarRowBatch, members: [Int])] = []
            for (index, make) in makes.enumerated() {
                guard let batch = make.batch else {
                    observing(index) { rows[index] = make.finish(make.stage()) }
                    continue
                }
                if let at = batches.firstIndex(where: { $0.batch === batch }) {
                    batches[at].members.append(index)
                } else {
                    batches.append((batch, [index]))
                }
            }
            for (batch, members) in batches {
                batch.begin()
                if members.count == 1 {
                    let index = members[0]
                    observing(index) {
                        let slot = makes[index].stage()
                        SidebarPerfCounters.add(.rowBatchRuns)
                        if batch.run() { rows[index] = makes[index].finish(slot) }
                    }
                    continue
                }
                var slots: [Int] = []
                slots.reserveCapacity(members.count)
                for index in members { observing(index) { slots.append(makes[index].stage()) } }
                SidebarPerfCounters.add(.rowBatchRuns)
                guard batch.run() else { continue }
                for (index, slot) in zip(members, slots) { observing(index) { rows[index] = makes[index].finish(slot) } }
            }
            return rows
        }
    }
}
