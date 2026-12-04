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
        /// What the batch keeps of slot `n` after it ran (the row's staged facts and its reply); nil: nothing.
        let staged: ((Int) -> Any?)?
        /// Adds a row again from what `staged` gave, reading no store: its slot, or nil when the batch cannot.
        let restage: ((Any) -> Int?)?

        /// A row mapped alone, with no batch.
        public init(_ map: @escaping () -> SidebarWorkspace) {
            batch = nil
            stage = { 0 }
            finish = { _ in map() }
            staged = nil
            restage = nil
        }

        /// A row of `batch`: `stage` adds it and returns its slot, `finish` maps it from the reply's slot. `staged` and
        /// `restage`, when given, let a row whose stage read nothing that changed since map again with no stage: the
        /// feed keeps what `staged` gave and hands it to `restage` in place of `stage`.
        public init(batch: any SidebarRowBatch, stage: @escaping () -> Int, finish: @escaping (Int) -> SidebarWorkspace,
                    staged: ((Int) -> Any?)? = nil, restage: ((Any) -> Int?)? = nil) {
            self.batch = batch
            self.stage = stage
            self.finish = finish
            self.staged = staged
            self.restage = restage
        }

        /// This make with `transform` run on its row (in the finish step, so what it reads is the row's to observe).
        public func then(_ transform: @escaping (SidebarWorkspace) -> SidebarWorkspace) -> Self {
            let stage = stage, finish = finish
            guard let batch else { return Self { transform(finish(stage())) } }
            return Self(batch: batch, stage: stage, finish: { transform(finish($0)) }, staged: staged, restage: restage)
        }

        /// The row now, in a batch of one; nil when its batch could not run.
        public func callAsFunction() -> SidebarWorkspace? { Self.rows([self]).first ?? nil }

        /// Which step of a row `rows` runs under the caller's observation.
        public enum Step { case stage, finish }

        /// The rows of `makes` in order: each batch begun, its rows staged, run once, then its rows finished, one
        /// batch at a time (batches may share buffers). Nil for a row whose batch could not run. `observing` runs each
        /// row's stage and finish (the feed observes each under the row's own observation; a row with no batch is one
        /// `.stage`) and tells the step whether it arms a new observation (true) or runs under one still armed (false):
        /// nothing that step read changed since it last ran. A stage under one still armed whose row has `kept` facts
        /// its make can `restage` adds the row again from them: no stage, no encoding. `keep` gets what each finished
        /// batched row may be added again from.
        public static func rows(_ makes: [Self], kept: [Any?] = [], observing: (Int, Step, (Bool) -> Void) -> Void = { _, _, body in body(true) },
                                keep: (Int, Any?) -> Void = { _, _ in }) -> [SidebarWorkspace?] {
            SidebarPerfCounters.add(.rowsMade, makes.count)
            var rows = [SidebarWorkspace?](repeating: nil, count: makes.count)
            var batches: [(batch: any SidebarRowBatch, members: [Int])] = []
            for (index, make) in makes.enumerated() {
                guard let batch = make.batch else {
                    observing(index, .stage) { _ in rows[index] = make.finish(make.stage()) }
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
                var slots: [Int] = [], staged = 0
                slots.reserveCapacity(members.count)
                for index in members {
                    let make = makes[index], facts = kept.indices.contains(index) ? kept[index] : nil
                    observing(index, .stage) { tracked in
                        if !tracked, let facts, let slot = make.restage?(facts) { return slots.append(slot) }
                        staged += 1
                        slots.append(make.stage())
                    }
                }
                // A batch whose rows all came back from their kept facts makes no rules call (`FaceRowBatch.run`).
                if staged > 0 { SidebarPerfCounters.add(.rowBatchRuns) }
                guard batch.run() else { continue }
                for (index, slot) in zip(members, slots) {
                    observing(index, .finish) { _ in rows[index] = makes[index].finish(slot) }
                    keep(index, makes[index].staged?(slot))
                }
            }
            return rows
        }
    }
}
