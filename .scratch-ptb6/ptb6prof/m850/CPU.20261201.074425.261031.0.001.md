# CPU Profile

| Duration | Samples | Interval | Functions |
|----------|---------|----------|----------|
| 13.24s | 11641 | 1.0ms | 1303 |

**Top 10:** `check` 24.4%, `check` 10.1%, `check` 9.6%, `check` 9.3%, `isLive` 7.1%, `rowFrameKey` 2.1%, `isLive` 1.6%, `ownTurn` 1.6%, `sorted` 1.5%, `check` 1.3%

## Hot Functions (Self Time)

| Self% | Self | Total% | Total | Function | Location |
|------:|-----:|-------:|------:|----------|----------|
| 24.4% | 3.23s | 24.4% | 3.24s | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:654` |
| 10.1% | 1.34s | 10.1% | 1.34s | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:608` |
| 9.6% | 1.27s | 12.0% | 1.60s | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:606` |
| 9.3% | 1.24s | 18.2% | 2.41s | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:627` |
| 7.1% | 951.9ms | 7.1% | 951.9ms | `isLive` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 2.1% | 290.0ms | 2.1% | 290.0ms | `rowFrameKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 1.6% | 221.1ms | 1.6% | 221.1ms | `isLive` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:216` |
| 1.6% | 213.2ms | 1.6% | 213.2ms | `ownTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:623` |
| 1.5% | 208.1ms | 1.5% | 208.1ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:913` |
| 1.3% | 177.1ms | 1.3% | 178.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:364` |
| 1.2% | 168.1ms | 1.2% | 169.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:365` |
| 1.0% | 138.2ms | 1.0% | 141.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:956` |
| 1.0% | 133.6ms | 1.0% | 133.6ms | `copyDataProperties` | `[native code]` |
| 0.9% | 131.1ms | 0.9% | 131.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:424` |
| 0.9% | 124.3ms | 0.9% | 131.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:630` |
| 0.8% | 117.6ms | 0.8% | 117.6ms | `slice` | `[native code]` |
| 0.8% | 109.3ms | 0.8% | 109.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:604` |
| 0.7% | 105.7ms | 0.8% | 108.9ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:607` |
| 0.6% | 84.8ms | 0.6% | 84.8ms | `set` | `[native code]` |
| 0.6% | 83.1ms | 0.6% | 83.1ms | `node:fs` | `node:fs:2` |
| 0.6% | 80.2ms | 0.6% | 80.2ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4073` |
| 0.6% | 79.6ms | 0.6% | 79.6ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11180` |
| 0.5% | 78.1ms | 0.5% | 78.1ms | `subarray` | `[native code]` |
| 0.5% | 74.3ms | 2.4% | 326.3ms | `filter` | `[native code]` |
| 0.4% | 56.1ms | 0.4% | 65.6ms | `find` | `[native code]` |
| 0.4% | 55.1ms | 0.4% | 60.7ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:720` |
| 0.4% | 55.0ms | 0.7% | 99.4ms | `anonymous` | `[native code]` |
| 0.3% | 51.6ms | 0.3% | 51.6ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4072` |
| 0.3% | 47.1ms | 0.3% | 47.1ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4070` |
| 0.2% | 39.2ms | 0.2% | 39.2ms | `rowFrameKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2860` |
| 0.2% | 27.2ms | 0.4% | 63.3ms | `some` | `[native code]` |
| 0.1% | 23.2ms | 98.5% | 13.05s | `forEach` | `[native code]` |
| 0.1% | 22.7ms | 0.1% | 22.7ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:94` |
| 0.1% | 21.2ms | 0.1% | 21.2ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4071` |
| 0.1% | 19.9ms | 0.1% | 19.9ms | `internal:primordials` | `internal:primordials:15` |
| 0.1% | 19.8ms | 0.1% | 19.8ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:54` |
| 0.1% | 19.8ms | 0.1% | 19.8ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.1% | 19.1ms | 0.2% | 35.9ms | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2946` |
| 0.1% | 17.9ms | 0.1% | 17.9ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.1% | 17.6ms | 0.3% | 47.3ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11182` |
| 0.1% | 16.2ms | 0.1% | 16.2ms | `messageRunFoldLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:240` |
| 0.1% | 15.4ms | 0.1% | 15.4ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:52` |
| 0.1% | 14.4ms | 0.1% | 14.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:748` |
| 0.1% | 14.2ms | 0.4% | 60.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:799` |
| 0.1% | 13.9ms | 0.1% | 13.9ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:374` |
| 0.0% | 12.3ms | 0.0% | 12.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1442` |
| 0.0% | 11.8ms | 0.0% | 11.8ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:764` |
| 0.0% | 11.7ms | 0.0% | 11.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 11.7ms | 0.0% | 11.7ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 11.5ms | 0.0% | 11.5ms | `pageShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18140` |
| 0.0% | 11.4ms | 0.0% | 11.4ms | `get` | `[native code]` |
| 0.0% | 11.0ms | 0.1% | 15.5ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1648` |
| 0.0% | 10.8ms | 2.1% | 280.8ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3670` |
| 0.0% | 10.7ms | 0.0% | 10.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11183` |
| 0.0% | 10.6ms | 0.0% | 10.6ms | `add` | `[native code]` |
| 0.0% | 10.4ms | 0.1% | 13.5ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4350` |
| 0.0% | 10.2ms | 0.0% | 12.5ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:446` |
| 0.0% | 10.1ms | 0.0% | 11.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:680` |
| 0.0% | 10.1ms | 0.0% | 10.1ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1610` |
| 0.0% | 9.5ms | 0.0% | 9.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:99` |
| 0.0% | 9.4ms | 0.0% | 9.4ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:95` |
| 0.0% | 9.0ms | 0.0% | 9.0ms | `Set` | `[native code]` |
| 0.0% | 9.0ms | 0.0% | 9.0ms | `has` | `[native code]` |
| 0.0% | 8.9ms | 0.0% | 11.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:819` |
| 0.0% | 8.8ms | 0.0% | 8.8ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 8.7ms | 0.1% | 14.6ms | `findIndex` | `[native code]` |
| 0.0% | 8.6ms | 0.2% | 32.7ms | `flatIntoArrayWithCallback` | `[native code]` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:721` |
| 0.0% | 8.2ms | 0.0% | 8.2ms | `agentKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/agentKey.ts:4` |
| 0.0% | 8.1ms | 0.0% | 8.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 8.0ms | 0.0% | 12.5ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:20` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `includes` | `[native code]` |
| 0.0% | 7.9ms | 0.0% | 8.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9917` |
| 0.0% | 7.7ms | 0.0% | 8.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10783` |
| 0.0% | 7.7ms | 0.0% | 7.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.0% | 7.6ms | 0.1% | 18.8ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1511` |
| 0.0% | 7.4ms | 0.0% | 7.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:47` |
| 0.0% | 7.3ms | 0.0% | 7.3ms | `WeakRef` | `[native code]` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:690` |
| 0.0% | 7.1ms | 0.0% | 9.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:804` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `parse` | `[native code]` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:586` |
| 0.0% | 6.9ms | 0.1% | 14.1ms | `flatMap` | `[native code]` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:623` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `push` | `[native code]` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:10` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3957` |
| 0.0% | 6.5ms | 0.1% | 13.4ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:167` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1631` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 6.5ms | 0.0% | 12.1ms | `every` | `[native code]` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts` |
| 0.0% | 6.5ms | 0.0% | 12.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4413` |
| 0.0% | 6.5ms | 0.0% | 8.6ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:187` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `assign` | `[native code]` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2925` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:257` |
| 0.0% | 6.1ms | 0.0% | 6.1ms | `cloneObject` | `[native code]` |
| 0.0% | 5.9ms | 0.0% | 8.3ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:517` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:517` |
| 0.0% | 5.8ms | 0.2% | 27.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4323` |
| 0.0% | 5.7ms | 0.0% | 11.8ms | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1375` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:165` |
| 0.0% | 5.6ms | 0.0% | 6.9ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:132` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10060` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11998` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:549` |
| 0.0% | 5.4ms | 0.6% | 83.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:301` |
| 0.0% | 5.4ms | 0.2% | 37.3ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1608` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `(unknown)` | `[native code]` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `Map` | `[native code]` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11965` |
| 0.0% | 5.4ms | 0.0% | 6.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4294` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9073` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:98` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `clear` | `[native code]` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:316` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5008` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1645` |
| 0.0% | 5.1ms | 0.0% | 7.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:406` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:551` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1549` |
| 0.0% | 4.9ms | 0.0% | 7.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:375` |
| 0.0% | 4.9ms | 0.0% | 6.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12003` |
| 0.0% | 4.8ms | 0.0% | 5.9ms | `sameIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:483` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10505` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:42` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:69` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `markAgentProgressSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:106` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 4.5ms | 0.5% | 74.5ms | `map` | `[native code]` |
| 0.0% | 4.5ms | 5.3% | 715.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:842` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2185` |
| 0.0% | 4.5ms | 0.0% | 7.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:955` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `isQuietThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:28` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `Date` | `[native code]` |
| 0.0% | 4.5ms | 0.1% | 14.9ms | `shapeAs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3942` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1011` |
| 0.0% | 4.4ms | 0.0% | 11.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1460` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:377` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:358` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `sort` | `[native code]` |
| 0.0% | 4.4ms | 0.2% | 39.0ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1902` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `gridScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:119` |
| 0.0% | 4.2ms | 0.2% | 35.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4403` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1606` |
| 0.0% | 4.2ms | 0.0% | 6.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4312` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:506` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2016` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2674` |
| 0.0% | 3.8ms | 0.0% | 7.2ms | `isBareAgentText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:22` |
| 0.0% | 3.8ms | 0.0% | 3.8ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:31` |
| 0.0% | 3.7ms | 0.0% | 4.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11945` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 3.6ms | 0.5% | 68.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:650` |
| 0.0% | 3.6ms | 0.0% | 4.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:703` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:305` |
| 0.0% | 3.6ms | 0.1% | 20.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:726` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:170` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:8791` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2765` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4577` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:720` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2360` |
| 0.0% | 3.5ms | 0.7% | 99.7ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3945` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:32` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:30` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:48` |
| 0.0% | 3.4ms | 0.0% | 5.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11955` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1647` |
| 0.0% | 3.4ms | 0.0% | 5.5ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4346` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9919` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1935` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `noticeUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1956` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:46` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10447` |
| 0.0% | 3.4ms | 0.1% | 15.3ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:61` |
| 0.0% | 3.4ms | 0.1% | 13.5ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:207` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `noteReplace` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `isRetryablePrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:563` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:751` |
| 0.0% | 3.3ms | 0.0% | 4.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:871` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:44` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `min` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 4.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1496` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `publish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:22` |
| 0.0% | 3.3ms | 4.8% | 642.5ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2242` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:66` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:674` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11984` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `delete` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `firstToken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/actionTrace.ts:215` |
| 0.0% | 3.3ms | 0.0% | 12.9ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:212` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:66` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:201` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:30` |
| 0.0% | 3.2ms | 0.0% | 8.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:810` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:230` |
| 0.0% | 3.2ms | 0.0% | 5.5ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:518` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11951` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:253` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/layoutCases.ts:131` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:9` |
| 0.0% | 3.2ms | 0.0% | 4.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11943` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1644` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2867` |
| 0.0% | 3.2ms | 0.0% | 6.3ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4569` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:203` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g` | `[native code]` |
| 0.0% | 3.2ms | 0.0% | 4.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:738` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:510` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11861` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `note` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:19` |
| 0.0% | 3.2ms | 0.0% | 4.3ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:119` |
| 0.0% | 3.1ms | 0.0% | 7.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:410` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11912` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:354` |
| 0.0% | 3.1ms | 0.0% | 6.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:774` |
| 0.0% | 3.1ms | 0.0% | 4.2ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:129` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12004` |
| 0.0% | 3.1ms | 0.0% | 13.2ms | `settleCompactions` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11444` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `isArray` | `[native code]` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `LINE` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 3.1ms | 0.4% | 57.9ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4307` |
| 0.0% | 3.1ms | 0.0% | 5.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12020` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:38` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:275` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `split` | `[native code]` |
| 0.0% | 3.0ms | 0.0% | 6.1ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2565` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:176` |
| 0.0% | 3.0ms | 0.0% | 4.1ms | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2866` |
| 0.0% | 3.0ms | 0.0% | 5.2ms | `readCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:52` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `startsWith` | `[native code]` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:469` |
| 0.0% | 2.9ms | 0.0% | 5.3ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4056` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:414` |
| 0.0% | 2.9ms | 0.0% | 5.7ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:144` |
| 0.0% | 2.8ms | 0.0% | 2.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:29` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2543` |
| 0.0% | 2.5ms | 9.7% | 1.28s | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:331` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:487` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `answeredInChat` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:426` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1389` |
| 0.0% | 2.4ms | 0.0% | 5.8ms | `retryTargetAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:351` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3343` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2039` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11717` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:656` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11954` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:623` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:169` |
| 0.0% | 2.4ms | 0.0% | 4.6ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:140` |
| 0.0% | 2.4ms | 4.7% | 630.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9893` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `checkIntegrity` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:73` |
| 0.0% | 2.4ms | 0.0% | 3.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11977` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4827` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1619` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1544` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:689` |
| 0.0% | 2.4ms | 0.0% | 3.5ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4328` |
| 0.0% | 2.4ms | 0.0% | 5.8ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11908` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:952` |
| 0.0% | 2.4ms | 0.0% | 3.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:998` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:287` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:20` |
| 0.0% | 2.3ms | 0.1% | 14.3ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:169` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11696` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `foldOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:519` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:530` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:208` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:428` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12006` |
| 0.0% | 2.3ms | 8.5% | 1.13s | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:323` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:462` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `entries` | `[native code]` |
| 0.0% | 2.3ms | 0.1% | 13.9ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3935` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:634` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `nativeBefore` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:17297` |
| 0.0% | 2.3ms | 0.0% | 3.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12021` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `wantUnder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:508` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11981` |
| 0.0% | 2.3ms | 0.2% | 31.4ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:375` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10890` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `isWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1786` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.3ms | 0.0% | 3.3ms | `prevDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2889` |
| 0.0% | 2.2ms | 0.0% | 3.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:54` |
| 0.0% | 2.2ms | 0.0% | 5.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:373` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:601` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.0% | 2.2ms | 0.0% | 11.5ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3948` |
| 0.0% | 2.2ms | 0.0% | 3.4ms | `performIteration` | `[native code]` |
| 0.0% | 2.2ms | 0.0% | 3.2ms | `withRetry` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` |
| 0.0% | 2.2ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11930` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4430` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `test` | `[native code]` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10016` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `isEditCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11891` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3480` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `keys` | `[native code]` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:363` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11753` |
| 0.0% | 2.2ms | 0.0% | 5.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11946` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:791` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:527` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:767` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i` | `[native code]` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `hasMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:6` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:127` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `textOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:230` |
| 0.0% | 2.2ms | 0.0% | 9.0ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:503` |
| 0.0% | 2.2ms | 0.0% | 8.8ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:320` |
| 0.0% | 2.1ms | 0.0% | 5.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:867` |
| 0.0% | 2.1ms | 0.0% | 6.8ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:839` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1903` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:289` |
| 0.0% | 2.1ms | 0.4% | 59.6ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1564` |
| 0.0% | 2.1ms | 0.1% | 18.4ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:258` |
| 0.0% | 2.1ms | 0.0% | 3.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:714` |
| 0.0% | 2.1ms | 0.1% | 15.0ms | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:71` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `opensTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4990` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11995` |
| 0.0% | 2.1ms | 0.0% | 3.1ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:166` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `followWindow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:70` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:82` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:177` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 3.3ms | `memberOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:171` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:499` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:153` |
| 0.0% | 2.1ms | 0.0% | 3.3ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4831` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10970` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3350` |
| 0.0% | 2.1ms | 0.0% | 3.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4429` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10995` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:42` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2310` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11424` |
| 0.0% | 2.1ms | 0.0% | 5.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1457` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1105` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:292` |
| 0.0% | 2.1ms | 0.2% | 34.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:769` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:371` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:384` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:299` |
| 0.0% | 2.1ms | 0.0% | 4.0ms | `stopRunning` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:827` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:530` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1349` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `deref` | `[native code]` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:380` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `base` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:133` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `replace` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3544` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:352` |
| 0.0% | 2.0ms | 0.0% | 3.1ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9577` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:449` |
| 0.0% | 2.0ms | 0.0% | 4.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 2.0ms | 0.6% | 83.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9965` |
| 0.0% | 2.0ms | 0.0% | 3.1ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1823` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:27` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10682` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `clearTimeout` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.0ms | 0.0% | 12.1ms | `hidesEveryCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:30` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:231` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:252` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:559` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `Symbol` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 5.4ms | `liveShellLabel` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4726` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:192` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11899` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isStepRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4548` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11609` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3580` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2270` |
| 0.0% | 2.0ms | 0.0% | 5.1ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4624` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isTurnPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:47` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1620` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `awaitsPermission` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2551` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:186` |
| 0.0% | 1.9ms | 0.0% | 5.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `values` | `[native code]` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:374` |
| 0.0% | 1.9ms | 0.1% | 23.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4209` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:31` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:831` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.9ms | 0.0% | 8.0ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4194` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2763` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9576` |
| 0.0% | 1.8ms | 0.0% | 3.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10279` |
| 0.0% | 1.8ms | 0.0% | 2.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2919` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `isWorkedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2014` |
| 0.0% | 1.4ms | 0.0% | 1.4ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:56` |
| 0.0% | 1.4ms | 0.0% | 1.4ms | `liveLineFrame` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:123` |
| 0.0% | 1.4ms | 0.0% | 1.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:425` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:105` |
| 0.0% | 1.3ms | 0.0% | 2.5ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4922` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:429` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3584` |
| 0.0% | 1.3ms | 0.9% | 129.6ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11151` |
| 0.0% | 1.3ms | 0.0% | 2.4ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2719` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `exec` | `[native code]` |
| 0.0% | 1.3ms | 0.1% | 18.2ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:22` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:181` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:137` |
| 0.0% | 1.3ms | 1.4% | 191.8ms | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3604` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2863` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `rowAirLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:37` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `noticeBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:217` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:468` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/(?<!\S)(?:--body(?:-file)?\|--title\|-b\|-t)(?:=\|\s+)((?:\\[\s\S]\|"(?:[^"\\]\|\\.)*"\|'[^']*'\|[^\s\\;&\|()"'])+)/g` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:75` |
| 0.0% | 1.2ms | 4.1% | 547.3ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:347` |
| 0.0% | 1.2ms | 0.0% | 4.4ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3917` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `markRecovered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 11.5ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:917` |
| 0.0% | 1.2ms | 0.2% | 27.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:676` |
| 0.0% | 1.2ms | 0.0% | 4.5ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1357` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4351` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:116` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:542` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `ownSteerIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 5.6ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1554` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1806` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foregroundAgents` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4606` |
| 0.0% | 1.2ms | 0.0% | 2.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4432` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sameMembers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 1.2ms | 0.0% | 2.5ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:127` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `bareWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4441` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shownAgentNames` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1996` |
| 0.0% | 1.2ms | 0.0% | 2.4ms | `foldBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4252` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2038` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `followWindow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2494` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveShellLabel` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4578` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:87` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `readMcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:66` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:400` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `compactedSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `summarize` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:387` |
| 0.0% | 1.2ms | 0.1% | 14.3ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:331` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:518` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 5.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4337` |
| 0.0% | 1.2ms | 0.0% | 3.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2549` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:368` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11924` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12035` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `checkIntegrity` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1409` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `hatSaysEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.0% | 1.2ms | 0.0% | 3.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11940` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1547` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `hatSaysEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:144` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `firstVisible` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/scrollAnchor.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4315` |
| 0.0% | 1.2ms | 0.0% | 3.6ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:857` |
| 0.0% | 1.2ms | 0.0% | 5.6ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4191` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:693` |
| 0.0% | 1.2ms | 0.0% | 3.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4322` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11031` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3581` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `exitCode` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:267` |
| 0.0% | 1.2ms | 0.0% | 4.5ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:495` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:443` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11708` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:841` |
| 0.0% | 1.2ms | 0.0% | 2.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:82` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11023` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1595` |
| 0.0% | 1.2ms | 0.0% | 2.3ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4330` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:526` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3848` |
| 0.0% | 1.2ms | 0.0% | 5.2ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2066` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 1.6% | 217.9ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:668` |
| 0.0% | 1.2ms | 0.0% | 2.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:805` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `trimmed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:1085` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:386` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:441` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4246` |
| 0.0% | 1.2ms | 0.0% | 8.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `keepsReplyRoom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2738` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1938` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10667` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4414` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `receivedAgentMessages` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4844` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4172` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:909` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1461` |
| 0.0% | 1.2ms | 0.0% | 3.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2767` |
| 0.0% | 1.2ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10721` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldsAsWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `at` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 4.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12002` |
| 0.0% | 1.2ms | 0.0% | 2.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:736` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4324` |
| 0.0% | 1.2ms | 0.0% | 6.6ms | `isReceivedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2148` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `drawnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3650` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:434` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:403` |
| 0.0% | 1.2ms | 0.0% | 5.3ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:254` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11119` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sinceAboveWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1659` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `ownerRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:318` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4195` |
| 0.0% | 1.2ms | 0.1% | 20.6ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1505` |
| 0.0% | 1.2ms | 0.0% | 5.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:986` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `promptRoot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18130` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:746` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:8` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `splice` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2496` |
| 0.0% | 1.2ms | 0.0% | 3.4ms | `recordedPromptParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/inlinePrompt.ts:181` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1566` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isSendRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:226` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:58` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2282` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `footerWorkingGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:308` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:71` |
| 0.0% | 1.1ms | 0.0% | 2.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4438` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1361` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10488` |
| 0.0% | 1.1ms | 0.0% | 6.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2402` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:916` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:833` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3914` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:311` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `memberKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:94` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:348` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:59` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:502` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/^\d+$/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11997` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `finish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:45` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `openSpans` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:43` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:728` |
| 0.0% | 1.1ms | 0.0% | 2.4ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:32` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4275` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `lineOriginOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:125` |
| 0.0% | 1.1ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10486` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3440` |
| 0.0% | 1.1ms | 0.0% | 3.7ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4300` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:533` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `steps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4908` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1446` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:633` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isFailed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeThoughts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 1.1ms | 0.0% | 3.7ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4633` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:156` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:879` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `topsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/^(turn_end\|turn_result\|status ready)$/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `incomingContext` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:40` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:77` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:91` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11022` |
| 0.0% | 1.1ms | 0.3% | 41.9ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3652` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 1.1ms | 0.0% | 5.6ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4916` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `canonicalOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.1ms | 0.0% | 2.3ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4828` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3528` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:28` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `runParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:54` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12024` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `newTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:121` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11172` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(module)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/marked/lib/marked.esm.js:38` |
| 0.0% | 1.1ms | 0.0% | 4.3ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1905` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2988` |
| 0.0% | 1.1ms | 0.0% | 2.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2362` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10584` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3527` |
| 0.0% | 1.1ms | 0.0% | 7.9ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:317` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:205` |
| 0.0% | 1.1ms | 0.0% | 2.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:334` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `promptEndsBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:1913` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9925` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `foldTailTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3042` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2929` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:421` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveCompaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4417` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:605` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10487` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts:104` |
| 0.0% | 1.1ms | 0.0% | 3.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:432` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveLineFrame` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:122` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3991` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:201` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10891` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `topsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1910` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `sinceAboveWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:392` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4310` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:419` |
| 0.0% | 1.1ms | 0.0% | 3.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2935` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `idleCompactingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:90` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:267` |
| 0.0% | 1.1ms | 0.0% | 6.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:795` |
| 0.0% | 1.1ms | 3.6% | 480.6ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2251` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:359` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:148` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:282` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10982` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4372` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `pasteRanges` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/promptCollapse.ts:93` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `trim` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:126` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:737` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10836` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `readSummaryCheckpoint` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/changes/turnCheckpointSource.ts:18` |
| 0.0% | 1.1ms | 0.0% | 2.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:975` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10990` |
| 0.0% | 1.1ms | 0.0% | 3.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:390` |
| 0.0% | 1.1ms | 0.0% | 5.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2309` |
| 0.0% | 1.1ms | 0.0% | 2.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4203` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2759` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:747` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:603` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts:62` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `sentByChief` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2568` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:56` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.0% | 1.1ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10478` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `listGrouped` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts:110` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11988` |
| 0.0% | 1.1ms | 0.1% | 16.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1504` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5015` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `heightAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `firstToken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/actionTrace.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `node:events` | `node:events:577` |
| 0.0% | 1.1ms | 0.0% | 11.4ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:513` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `foldOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:218` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:332` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptCountAwaited` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:208` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 4.5ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10367` |
| 0.0% | 1.0ms | 0.4% | 63.6ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:386` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `approvedPlanOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/approvedPlan.ts:17` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:353` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4286` |
| 0.0% | 1.0ms | 0.0% | 3.3ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4210` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9926` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `endedTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11990` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4629` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3908` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1646` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `currentLanguage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts` |
| 0.0% | 1.0ms | 0.0% | 6.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:653` |
| 0.0% | 1.0ms | 0.1% | 18.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11942` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isToolDiscoveryNoise` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:11` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 1.0ms | 0.0% | 2.0ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4678` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:128` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `noteReadWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11823` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:441` |
| 0.0% | 1.0ms | 0.0% | 2.0ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11710` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3012` |
| 0.0% | 1.0ms | 0.0% | 3.6ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:180` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:449` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:616` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2760` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:685` |
| 0.0% | 1.0ms | 0.0% | 2.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2434` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `firstDateUnchanged` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 2.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12011` |
| 0.0% | 1.0ms | 0.0% | 3.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:960` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:255` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:100` |
| 0.0% | 1.0ms | 0.0% | 4.0ms | `startsSession` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1415` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10853` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:97` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:23` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `prevDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 9.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:869` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11973` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:259` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:788` |
| 0.0% | 1.0ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11966` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `endsDrawingRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9370` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compactPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4454` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:128` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:389` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `formerNamesOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sessionList.ts` |
| 0.0% | 1.0ms | 0.0% | 2.0ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:145` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:408` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldedRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:171` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:621` |
| 0.0% | 1.0ms | 0.0% | 10.6ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4998` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9931` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `afterHead` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:69` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `drawnAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isLiveThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1892` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sessionUpdate` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/records.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `markTranscriptSummaryVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:440` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isIncomingRunLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2867` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:332` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3352` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stuckAttention` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/loopEpisode.ts:35` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:45` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/"(?:[^"\\]\|\\.)*"\|'[^']*'/g` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `matchAll` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11108` |
| 0.0% | 1.0ms | 0.0% | 2.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11928` |
| 0.0% | 1.0ms | 0.0% | 3.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3016` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:757` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stringify` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 5.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.0ms | 0.0% | 4.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4242` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `unsentTaken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13259` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:534` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 3.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11872` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11686` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `putOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:48` |
| 0.0% | 1.0ms | 0.0% | 10.8ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:318` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:589` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9487` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3671` |
| 0.0% | 1.0ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5018` |
| 0.0% | 1.0ms | 0.0% | 5.7ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1904` |
| 0.0% | 1.0ms | 0.0% | 8.4ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:106` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10694` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:371` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:622` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2879` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10583` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2766` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isRetryablePrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:258` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:425` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:359` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4404` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11274` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:933` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `update` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:37` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isButtonFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4268` |
| 0.0% | 1.0ms | 0.0% | 5.5ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1948` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:448` |
| 0.0% | 999us | 0.0% | 3.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:383` |
| 0.0% | 997us | 0.0% | 997us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:82` |
| 0.0% | 997us | 0.0% | 997us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1445` |
| 0.0% | 997us | 0.0% | 997us | `sendingTo` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 996us | 0.0% | 996us | `isLiveStep` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 996us | 0.0% | 996us | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:97` |
| 0.0% | 995us | 0.0% | 995us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:749` |
| 0.0% | 994us | 0.0% | 994us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1520` |
| 0.0% | 992us | 0.0% | 992us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2546` |
| 0.0% | 992us | 0.0% | 992us | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:917` |
| 0.0% | 991us | 0.0% | 991us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10373` |
| 0.0% | 990us | 0.0% | 990us | `/\s+/` | `[native code]` |
| 0.0% | 989us | 0.0% | 8.8ms | `appendLaneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:596` |
| 0.0% | 988us | 0.0% | 988us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3443` |
| 0.0% | 988us | 0.0% | 988us | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:83` |
| 0.0% | 987us | 0.0% | 2.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:525` |
| 0.0% | 987us | 0.0% | 2.1ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4243` |
| 0.0% | 984us | 0.0% | 984us | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4631` |
| 0.0% | 983us | 0.0% | 2.0ms | `foldsAsWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2168` |
| 0.0% | 981us | 0.0% | 981us | `repliesOnly` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1681` |
| 0.0% | 976us | 0.0% | 976us | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11154` |
| 0.0% | 975us | 0.0% | 975us | `sessionEntryList` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11633` |
| 0.0% | 974us | 0.0% | 974us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3849` |
| 0.0% | 973us | 0.0% | 973us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10943` |
| 0.0% | 973us | 0.0% | 973us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1999` |
| 0.0% | 972us | 0.0% | 972us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10876` |
| 0.0% | 972us | 0.0% | 972us | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 972us | 0.0% | 5.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10993` |
| 0.0% | 971us | 0.0% | 2.1ms | `withoutReadWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3749` |
| 0.0% | 971us | 0.0% | 971us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12014` |
| 0.0% | 971us | 0.0% | 971us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10028` |
| 0.0% | 971us | 0.0% | 971us | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:343` |
| 0.0% | 970us | 0.0% | 970us | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:424` |
| 0.0% | 970us | 0.0% | 970us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2577` |
| 0.0% | 970us | 0.0% | 970us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10746` |
| 0.0% | 970us | 0.0% | 970us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:786` |
| 0.0% | 970us | 0.0% | 970us | `trimPreparedRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 969us | 0.0% | 969us | `isSendRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 968us | 0.0% | 968us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11191` |
| 0.0% | 967us | 0.0% | 967us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1968` |
| 0.0% | 967us | 0.0% | 967us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 966us | 0.0% | 966us | `publishRowSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:104` |
| 0.0% | 964us | 0.0% | 964us | `getRandomValues` | `[native code]` |
| 0.0% | 963us | 0.0% | 963us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3839` |
| 0.0% | 962us | 0.0% | 962us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11035` |
| 0.0% | 961us | 0.0% | 1.9ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4206` |
| 0.0% | 961us | 0.0% | 961us | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:394` |
| 0.0% | 957us | 0.0% | 957us | `node:fs` | `node:fs:538` |
| 0.0% | 957us | 0.0% | 957us | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts` |
| 0.0% | 954us | 0.0% | 954us | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4552` |
| 0.0% | 953us | 0.0% | 953us | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:382` |
| 0.0% | 952us | 0.0% | 952us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4402` |
| 0.0% | 951us | 0.0% | 951us | `rowAirLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 950us | 0.0% | 950us | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2741` |
| 0.0% | 950us | 0.0% | 950us | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` |
| 0.0% | 949us | 3.7% | 495.5ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1484` |
| 0.0% | 945us | 0.0% | 945us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:436` |
| 0.0% | 943us | 0.0% | 943us | `endedTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3206` |
| 0.0% | 942us | 0.0% | 942us | `autoSessionOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/autoSession/autoSession.ts:53` |
| 0.0% | 940us | 0.0% | 940us | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:112` |
| 0.0% | 939us | 0.0% | 939us | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4997` |
| 0.0% | 939us | 0.0% | 939us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3844` |
| 0.0% | 938us | 0.0% | 938us | `shapedLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 938us | 0.0% | 938us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:936` |
| 0.0% | 938us | 0.0% | 938us | `subagentsLeft` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1358` |
| 0.0% | 937us | 0.1% | 16.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1453` |
| 0.0% | 935us | 0.0% | 935us | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:468` |
| 0.0% | 934us | 0.0% | 934us | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:133` |
| 0.0% | 932us | 0.0% | 932us | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1166` |
| 0.0% | 932us | 0.0% | 2.0ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:32` |
| 0.0% | 930us | 0.0% | 930us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:511` |
| 0.0% | 928us | 0.0% | 928us | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` |
| 0.0% | 928us | 0.0% | 928us | `isPlumbingCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 928us | 0.0% | 928us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 927us | 0.0% | 927us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10978` |
| 0.0% | 927us | 0.0% | 927us | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4495` |
| 0.0% | 926us | 0.0% | 926us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:699` |
| 0.0% | 926us | 0.0% | 1.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10989` |
| 0.0% | 926us | 0.0% | 5.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11029` |
| 0.0% | 925us | 0.0% | 925us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 924us | 0.0% | 4.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11975` |
| 0.0% | 924us | 0.0% | 924us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1972` |
| 0.0% | 923us | 0.0% | 923us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:770` |
| 0.0% | 923us | 0.0% | 923us | `max` | `[native code]` |
| 0.0% | 922us | 0.1% | 22.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:725` |
| 0.0% | 921us | 0.3% | 46.8ms | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:126` |
| 0.0% | 921us | 0.0% | 921us | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:514` |
| 0.0% | 917us | 0.0% | 917us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1403` |
| 0.0% | 915us | 0.0% | 915us | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4996` |
| 0.0% | 913us | 0.0% | 913us | `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` | `[native code]` |
| 0.0% | 912us | 0.0% | 912us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:97` |
| 0.0% | 912us | 0.0% | 912us | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 911us | 0.0% | 911us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:981` |
| 0.0% | 906us | 0.0% | 906us | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 904us | 0.0% | 904us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:196` |
| 0.0% | 903us | 0.0% | 903us | `isReply` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts` |
| 0.0% | 902us | 0.0% | 902us | `laneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts` |
| 0.0% | 899us | 0.0% | 899us | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2755` |
| 0.0% | 897us | 0.0% | 897us | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:427` |
| 0.0% | 897us | 0.0% | 897us | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2186` |
| 0.0% | 896us | 0.1% | 15.0ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |

## Call Tree (Total Time)

| Total% | Total | Self% | Self | Function | Location |
|-------:|------:|------:|-----:|----------|----------|
| 98.5% | 13.05s | 0.1% | 23.2ms | `forEach` | `[native code]` |
| 98.2% | 13.00s | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/scripts/chat-sim.ts:664` |
| 98.1% | 12.99s | 0.0% | 0us | `runSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:848` |
| 75.2% | 9.96s | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:850` |
| 24.4% | 3.24s | 24.4% | 3.23s | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:654` |
| 22.8% | 3.02s | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:849` |
| 18.2% | 2.41s | 9.3% | 1.24s | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:627` |
| 12.0% | 1.60s | 9.6% | 1.27s | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:606` |
| 10.1% | 1.34s | 10.1% | 1.34s | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:608` |
| 9.7% | 1.28s | 0.0% | 2.5ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:331` |
| 8.5% | 1.13s | 0.0% | 2.3ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:323` |
| 7.1% | 951.9ms | 7.1% | 951.9ms | `isLive` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 5.3% | 715.1ms | 0.0% | 4.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:842` |
| 4.8% | 642.5ms | 0.0% | 3.3ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2242` |
| 4.7% | 630.1ms | 0.0% | 2.4ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9893` |
| 4.1% | 547.3ms | 0.0% | 1.2ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:347` |
| 3.7% | 495.5ms | 0.0% | 949us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1484` |
| 3.6% | 480.6ms | 0.0% | 1.1ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2251` |
| 3.5% | 465.8ms | 0.0% | 0us | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11618` |
| 2.6% | 354.7ms | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4245` |
| 2.4% | 326.3ms | 0.5% | 74.3ms | `filter` | `[native code]` |
| 2.2% | 292.8ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11895` |
| 2.1% | 290.0ms | 2.1% | 290.0ms | `rowFrameKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 2.1% | 280.8ms | 0.0% | 10.8ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3670` |
| 1.6% | 221.1ms | 1.6% | 221.1ms | `isLive` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:216` |
| 1.6% | 217.9ms | 0.0% | 1.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:668` |
| 1.6% | 213.2ms | 1.6% | 213.2ms | `ownTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:623` |
| 1.6% | 213.2ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:668` |
| 1.5% | 208.1ms | 1.5% | 208.1ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:913` |
| 1.4% | 191.8ms | 0.0% | 1.3ms | `liveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3604` |
| 1.3% | 178.3ms | 1.3% | 177.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:364` |
| 1.2% | 169.7ms | 0.0% | 0us | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3799` |
| 1.2% | 169.3ms | 1.2% | 168.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:365` |
| 1.1% | 152.1ms | 0.0% | 0us | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4075` |
| 1.0% | 141.4ms | 1.0% | 138.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:956` |
| 1.0% | 133.6ms | 1.0% | 133.6ms | `copyDataProperties` | `[native code]` |
| 1.0% | 132.7ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11046` |
| 0.9% | 131.2ms | 0.9% | 124.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:630` |
| 0.9% | 131.1ms | 0.9% | 131.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:424` |
| 0.9% | 129.6ms | 0.0% | 1.3ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11151` |
| 0.8% | 117.6ms | 0.8% | 117.6ms | `slice` | `[native code]` |
| 0.8% | 109.3ms | 0.8% | 109.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:604` |
| 0.8% | 108.9ms | 0.7% | 105.7ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:607` |
| 0.7% | 99.7ms | 0.0% | 3.5ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3945` |
| 0.7% | 99.4ms | 0.4% | 55.0ms | `anonymous` | `[native code]` |
| 0.6% | 84.8ms | 0.6% | 84.8ms | `set` | `[native code]` |
| 0.6% | 83.6ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9965` |
| 0.6% | 83.1ms | 0.0% | 5.4ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:301` |
| 0.6% | 83.1ms | 0.6% | 83.1ms | `node:fs` | `node:fs:2` |
| 0.6% | 80.2ms | 0.6% | 80.2ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4073` |
| 0.6% | 79.6ms | 0.6% | 79.6ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11180` |
| 0.5% | 78.1ms | 0.5% | 78.1ms | `subarray` | `[native code]` |
| 0.5% | 75.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11034` |
| 0.5% | 74.5ms | 0.0% | 4.5ms | `map` | `[native code]` |
| 0.5% | 72.0ms | 0.0% | 0us | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:452` |
| 0.5% | 68.4ms | 0.0% | 3.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:650` |
| 0.4% | 65.6ms | 0.4% | 56.1ms | `find` | `[native code]` |
| 0.4% | 63.6ms | 0.0% | 1.0ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:386` |
| 0.4% | 63.3ms | 0.2% | 27.2ms | `some` | `[native code]` |
| 0.4% | 61.3ms | 0.0% | 0us | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:423` |
| 0.4% | 60.7ms | 0.4% | 55.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:720` |
| 0.4% | 60.7ms | 0.0% | 0us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:799` |
| 0.4% | 60.7ms | 0.1% | 14.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:799` |
| 0.4% | 59.6ms | 0.0% | 2.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1564` |
| 0.4% | 57.9ms | 0.0% | 3.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4307` |
| 0.4% | 54.6ms | 0.0% | 0us | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4081` |
| 0.4% | 53.8ms | 0.0% | 0us | `bound require` | `[native code]` |
| 0.4% | 53.8ms | 0.0% | 0us | `(anonymous)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/react/index.js:6` |
| 0.4% | 53.8ms | 0.0% | 0us | `require` | `[native code]` |
| 0.4% | 53.1ms | 0.0% | 0us | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:405` |
| 0.3% | 52.1ms | 0.0% | 0us | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:471` |
| 0.3% | 52.1ms | 0.0% | 0us | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:358` |
| 0.3% | 51.6ms | 0.3% | 51.6ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4072` |
| 0.3% | 47.6ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:20` |
| 0.3% | 47.6ms | 0.0% | 0us | `gridLength` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` |
| 0.3% | 47.5ms | 0.0% | 0us | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3675` |
| 0.3% | 47.3ms | 0.1% | 17.6ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11182` |
| 0.3% | 47.1ms | 0.3% | 47.1ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4070` |
| 0.3% | 46.9ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:914` |
| 0.3% | 46.8ms | 0.0% | 921us | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:126` |
| 0.3% | 41.9ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3652` |
| 0.3% | 41.7ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:723` |
| 0.2% | 39.5ms | 0.0% | 0us | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4086` |
| 0.2% | 39.2ms | 0.2% | 39.2ms | `rowFrameKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2860` |
| 0.2% | 39.0ms | 0.0% | 4.4ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1902` |
| 0.2% | 37.8ms | 0.0% | 0us | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:944` |
| 0.2% | 37.3ms | 0.0% | 5.4ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1608` |
| 0.2% | 35.9ms | 0.1% | 19.1ms | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2946` |
| 0.2% | 35.4ms | 0.0% | 4.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4403` |
| 0.2% | 34.5ms | 0.0% | 2.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:769` |
| 0.2% | 34.0ms | 0.0% | 0us | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:332` |
| 0.2% | 33.6ms | 0.0% | 0us | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4085` |
| 0.2% | 32.7ms | 0.0% | 8.6ms | `flatIntoArrayWithCallback` | `[native code]` |
| 0.2% | 31.4ms | 0.0% | 2.3ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:375` |
| 0.2% | 29.6ms | 0.0% | 0us | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:448` |
| 0.2% | 27.4ms | 0.0% | 5.8ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4323` |
| 0.2% | 27.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:676` |
| 0.2% | 27.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10996` |
| 0.1% | 25.6ms | 0.0% | 0us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:199` |
| 0.1% | 25.6ms | 0.0% | 0us | `pullRequestSourceCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:136` |
| 0.1% | 23.6ms | 0.0% | 0us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3972` |
| 0.1% | 23.6ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:724` |
| 0.1% | 23.6ms | 0.0% | 1.9ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4209` |
| 0.1% | 23.5ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2435` |
| 0.1% | 23.0ms | 0.0% | 0us | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4083` |
| 0.1% | 22.9ms | 0.0% | 922us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:725` |
| 0.1% | 22.7ms | 0.1% | 22.7ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:94` |
| 0.1% | 21.2ms | 0.1% | 21.2ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4071` |
| 0.1% | 20.6ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1505` |
| 0.1% | 20.6ms | 0.0% | 0us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:703` |
| 0.1% | 20.2ms | 0.0% | 3.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:726` |
| 0.1% | 19.9ms | 0.0% | 0us | `internal:repl/node-primordials` | `internal:repl/node-primordials:2` |
| 0.1% | 19.9ms | 0.1% | 19.9ms | `internal:primordials` | `internal:primordials:15` |
| 0.1% | 19.9ms | 0.0% | 0us | `node:readline` | `node:readline:2` |
| 0.1% | 19.8ms | 0.1% | 19.8ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:54` |
| 0.1% | 19.8ms | 0.1% | 19.8ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.1% | 18.8ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10953` |
| 0.1% | 18.8ms | 0.0% | 7.6ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1511` |
| 0.1% | 18.4ms | 0.0% | 2.1ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:258` |
| 0.1% | 18.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2590` |
| 0.1% | 18.2ms | 0.0% | 1.3ms | `startedTasks` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:22` |
| 0.1% | 18.2ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11942` |
| 0.1% | 17.9ms | 0.1% | 17.9ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.1% | 17.7ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10947` |
| 0.1% | 16.9ms | 0.0% | 0us | `startOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:33` |
| 0.1% | 16.9ms | 0.0% | 0us | `checkIntegrity` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:76` |
| 0.1% | 16.9ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10380` |
| 0.1% | 16.4ms | 0.0% | 1.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1504` |
| 0.1% | 16.3ms | 0.0% | 937us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1453` |
| 0.1% | 16.2ms | 0.1% | 16.2ms | `messageRunFoldLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:240` |
| 0.1% | 15.8ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/scripts/chat-sim.ts:616` |
| 0.1% | 15.5ms | 0.0% | 11.0ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1648` |
| 0.1% | 15.4ms | 0.1% | 15.4ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:52` |
| 0.1% | 15.3ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:919` |
| 0.1% | 15.3ms | 0.0% | 3.4ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:61` |
| 0.1% | 15.0ms | 0.0% | 896us | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.1% | 15.0ms | 0.0% | 2.1ms | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:71` |
| 0.1% | 14.9ms | 0.0% | 4.5ms | `shapeAs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3942` |
| 0.1% | 14.9ms | 0.0% | 0us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:798` |
| 0.1% | 14.7ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.1% | 14.6ms | 0.0% | 8.7ms | `findIndex` | `[native code]` |
| 0.1% | 14.4ms | 0.1% | 14.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:748` |
| 0.1% | 14.3ms | 0.0% | 1.2ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:331` |
| 0.1% | 14.3ms | 0.0% | 2.3ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:169` |
| 0.1% | 14.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2481` |
| 0.1% | 14.2ms | 0.0% | 0us | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1966` |
| 0.1% | 14.1ms | 0.0% | 6.9ms | `flatMap` | `[native code]` |
| 0.1% | 13.9ms | 0.1% | 13.9ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:374` |
| 0.1% | 13.9ms | 0.0% | 2.3ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3935` |
| 0.1% | 13.7ms | 0.0% | 0us | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:138` |
| 0.1% | 13.6ms | 0.0% | 0us | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:366` |
| 0.1% | 13.5ms | 0.0% | 10.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4350` |
| 0.1% | 13.5ms | 0.0% | 3.4ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:207` |
| 0.1% | 13.4ms | 0.0% | 6.5ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:167` |
| 0.0% | 13.2ms | 0.0% | 3.1ms | `settleCompactions` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11444` |
| 0.0% | 12.9ms | 0.0% | 3.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:212` |
| 0.0% | 12.6ms | 0.0% | 0us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` |
| 0.0% | 12.5ms | 0.0% | 8.0ms | `hasTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:20` |
| 0.0% | 12.5ms | 0.0% | 10.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:446` |
| 0.0% | 12.3ms | 0.0% | 12.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1442` |
| 0.0% | 12.1ms | 0.0% | 6.5ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4413` |
| 0.0% | 12.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2792` |
| 0.0% | 12.1ms | 0.0% | 2.0ms | `hidesEveryCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:30` |
| 0.0% | 12.1ms | 0.0% | 6.5ms | `every` | `[native code]` |
| 0.0% | 12.1ms | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4406` |
| 0.0% | 11.8ms | 0.0% | 5.7ms | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1375` |
| 0.0% | 11.8ms | 0.0% | 11.8ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:764` |
| 0.0% | 11.7ms | 0.0% | 11.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 11.7ms | 0.0% | 11.7ms | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 11.5ms | 0.0% | 0us | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11612` |
| 0.0% | 11.5ms | 0.0% | 11.5ms | `pageShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18140` |
| 0.0% | 11.5ms | 0.0% | 2.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3948` |
| 0.0% | 11.5ms | 0.0% | 1.2ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:917` |
| 0.0% | 11.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10909` |
| 0.0% | 11.4ms | 0.0% | 1.1ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:513` |
| 0.0% | 11.4ms | 0.0% | 11.4ms | `get` | `[native code]` |
| 0.0% | 11.2ms | 0.0% | 8.9ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:819` |
| 0.0% | 11.1ms | 0.0% | 10.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:680` |
| 0.0% | 11.1ms | 0.0% | 4.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1460` |
| 0.0% | 11.0ms | 0.0% | 0us | `runSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:847` |
| 0.0% | 10.8ms | 0.0% | 1.0ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:318` |
| 0.0% | 10.7ms | 0.0% | 0us | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1807` |
| 0.0% | 10.7ms | 0.0% | 10.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11183` |
| 0.0% | 10.6ms | 0.0% | 1.0ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4998` |
| 0.0% | 10.6ms | 0.0% | 10.6ms | `add` | `[native code]` |
| 0.0% | 10.1ms | 0.0% | 10.1ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1610` |
| 0.0% | 9.9ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10884` |
| 0.0% | 9.9ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:869` |
| 0.0% | 9.7ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:768` |
| 0.0% | 9.5ms | 0.0% | 9.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:99` |
| 0.0% | 9.4ms | 0.0% | 9.4ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:95` |
| 0.0% | 9.4ms | 0.0% | 7.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:804` |
| 0.0% | 9.2ms | 0.0% | 0us | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4868` |
| 0.0% | 9.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10600` |
| 0.0% | 9.0ms | 0.0% | 2.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:503` |
| 0.0% | 9.0ms | 0.0% | 9.0ms | `Set` | `[native code]` |
| 0.0% | 9.0ms | 0.0% | 0us | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.0% | 9.0ms | 0.0% | 9.0ms | `has` | `[native code]` |
| 0.0% | 8.9ms | 0.0% | 7.9ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9917` |
| 0.0% | 8.9ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2295` |
| 0.0% | 8.9ms | 0.0% | 0us | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:27` |
| 0.0% | 8.8ms | 0.0% | 2.2ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:320` |
| 0.0% | 8.8ms | 0.0% | 989us | `appendLaneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:596` |
| 0.0% | 8.8ms | 0.0% | 8.8ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 8.7ms | 0.0% | 7.7ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10783` |
| 0.0% | 8.6ms | 0.0% | 6.5ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:187` |
| 0.0% | 8.6ms | 0.0% | 0us | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:270` |
| 0.0% | 8.6ms | 0.0% | 0us | `joins` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:265` |
| 0.0% | 8.5ms | 0.0% | 8.5ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:721` |
| 0.0% | 8.4ms | 0.0% | 1.0ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` |
| 0.0% | 8.4ms | 0.0% | 3.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:810` |
| 0.0% | 8.3ms | 0.0% | 5.9ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:517` |
| 0.0% | 8.2ms | 0.0% | 8.2ms | `agentKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/agentKey.ts:4` |
| 0.0% | 8.2ms | 0.0% | 0us | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:69` |
| 0.0% | 8.2ms | 0.0% | 0us | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:54` |
| 0.0% | 8.2ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` |
| 0.0% | 8.2ms | 0.0% | 0us | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4876` |
| 0.0% | 8.1ms | 0.0% | 8.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 8.1ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` |
| 0.0% | 8.0ms | 0.0% | 1.9ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4194` |
| 0.0% | 8.0ms | 0.0% | 0us | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:945` |
| 0.0% | 7.9ms | 0.0% | 1.1ms | `appendThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:317` |
| 0.0% | 7.9ms | 0.0% | 7.9ms | `includes` | `[native code]` |
| 0.0% | 7.8ms | 0.0% | 0us | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2070` |
| 0.0% | 7.7ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10664` |
| 0.0% | 7.7ms | 0.0% | 7.7ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` |
| 0.0% | 7.6ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10772` |
| 0.0% | 7.5ms | 0.0% | 0us | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.0% | 7.5ms | 0.0% | 4.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` |
| 0.0% | 7.4ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2574` |
| 0.0% | 7.4ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2637` |
| 0.0% | 7.4ms | 0.0% | 7.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:47` |
| 0.0% | 7.3ms | 0.0% | 5.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:406` |
| 0.0% | 7.3ms | 0.0% | 7.3ms | `WeakRef` | `[native code]` |
| 0.0% | 7.2ms | 0.0% | 3.8ms | `isBareAgentText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:22` |
| 0.0% | 7.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` |
| 0.0% | 7.2ms | 0.0% | 7.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:690` |
| 0.0% | 7.1ms | 0.0% | 3.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:410` |
| 0.0% | 7.1ms | 0.0% | 4.9ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:375` |
| 0.0% | 7.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2693` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `parse` | `[native code]` |
| 0.0% | 6.9ms | 0.0% | 0us | `readMcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:69` |
| 0.0% | 6.9ms | 0.0% | 0us | `parseJSON` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:584` |
| 0.0% | 6.9ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:795` |
| 0.0% | 6.9ms | 0.0% | 6.9ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:586` |
| 0.0% | 6.9ms | 0.0% | 5.6ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:132` |
| 0.0% | 6.8ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:242` |
| 0.0% | 6.8ms | 0.0% | 2.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:839` |
| 0.0% | 6.7ms | 0.0% | 6.7ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:623` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `push` | `[native code]` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:10` |
| 0.0% | 6.6ms | 0.0% | 3.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:774` |
| 0.0% | 6.6ms | 0.0% | 1.2ms | `isReceivedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2148` |
| 0.0% | 6.6ms | 0.0% | 0us | `isAgentPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2154` |
| 0.0% | 6.6ms | 0.0% | 6.6ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3957` |
| 0.0% | 6.5ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1378` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1631` |
| 0.0% | 6.5ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1443` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 6.5ms | 0.0% | 6.5ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts` |
| 0.0% | 6.4ms | 0.0% | 6.4ms | `seekReplay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 6.4ms | 0.0% | 0us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:204` |
| 0.0% | 6.4ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1377` |
| 0.0% | 6.4ms | 0.0% | 4.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4312` |
| 0.0% | 6.4ms | 0.0% | 5.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4294` |
| 0.0% | 6.3ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2402` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `assign` | `[native code]` |
| 0.0% | 6.3ms | 0.0% | 6.3ms | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 6.3ms | 0.0% | 1.0ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:653` |
| 0.0% | 6.3ms | 0.0% | 3.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4569` |
| 0.0% | 6.2ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:974` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2925` |
| 0.0% | 6.2ms | 0.0% | 6.2ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:257` |
| 0.0% | 6.2ms | 0.0% | 0us | `shownAgentNames` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1997` |
| 0.0% | 6.1ms | 0.0% | 6.1ms | `cloneObject` | `[native code]` |
| 0.0% | 6.1ms | 0.0% | 0us | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.0% | 6.1ms | 0.0% | 3.0ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2565` |
| 0.0% | 6.1ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` |
| 0.0% | 6.0ms | 0.0% | 4.9ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12003` |
| 0.0% | 5.9ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:986` |
| 0.0% | 5.9ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:801` |
| 0.0% | 5.9ms | 0.0% | 4.8ms | `sameIds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:483` |
| 0.0% | 5.9ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2439` |
| 0.0% | 5.9ms | 0.0% | 5.9ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.0% | 5.8ms | 0.0% | 5.8ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:517` |
| 0.0% | 5.8ms | 0.0% | 2.4ms | `retryTargetAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:351` |
| 0.0% | 5.8ms | 0.0% | 3.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11955` |
| 0.0% | 5.8ms | 0.0% | 2.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11908` |
| 0.0% | 5.8ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:108` |
| 0.0% | 5.8ms | 0.0% | 0us | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9887` |
| 0.0% | 5.7ms | 0.0% | 2.9ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:144` |
| 0.0% | 5.7ms | 0.0% | 926us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11029` |
| 0.0% | 5.7ms | 0.0% | 5.7ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:165` |
| 0.0% | 5.7ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10942` |
| 0.0% | 5.7ms | 0.0% | 1.0ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1904` |
| 0.0% | 5.7ms | 0.0% | 0us | `endAssistantSegment` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11599` |
| 0.0% | 5.6ms | 0.0% | 1.1ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4916` |
| 0.0% | 5.6ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2704` |
| 0.0% | 5.6ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1554` |
| 0.0% | 5.6ms | 0.0% | 5.6ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10060` |
| 0.0% | 5.6ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4191` |
| 0.0% | 5.5ms | 0.0% | 0us | `isReply` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1870` |
| 0.0% | 5.5ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2309` |
| 0.0% | 5.5ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11946` |
| 0.0% | 5.5ms | 0.0% | 1.0ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 5.5ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1534` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11998` |
| 0.0% | 5.5ms | 0.0% | 5.5ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 5.5ms | 0.0% | 3.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:518` |
| 0.0% | 5.5ms | 0.0% | 3.4ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4346` |
| 0.0% | 5.5ms | 0.0% | 0us | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2871` |
| 0.0% | 5.5ms | 0.0% | 0us | `nextDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2874` |
| 0.0% | 5.5ms | 0.0% | 2.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:867` |
| 0.0% | 5.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10597` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:549` |
| 0.0% | 5.4ms | 0.0% | 972us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10993` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `(unknown)` | `[native code]` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `Map` | `[native code]` |
| 0.0% | 5.4ms | 0.0% | 2.0ms | `liveShellLabel` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4726` |
| 0.0% | 5.4ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4337` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` |
| 0.0% | 5.4ms | 0.0% | 5.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11965` |
| 0.0% | 5.4ms | 0.0% | 3.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12020` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9073` |
| 0.0% | 5.3ms | 0.0% | 2.9ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4056` |
| 0.0% | 5.3ms | 0.0% | 0us | `dated` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4553` |
| 0.0% | 5.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10647` |
| 0.0% | 5.3ms | 0.0% | 0us | `member` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:66` |
| 0.0% | 5.3ms | 0.0% | 2.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:373` |
| 0.0% | 5.3ms | 0.0% | 0us | `runIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:127` |
| 0.0% | 5.3ms | 0.0% | 2.1ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1457` |
| 0.0% | 5.3ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.0% | 5.3ms | 0.0% | 5.3ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:98` |
| 0.0% | 5.3ms | 0.0% | 1.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:254` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `clear` | `[native code]` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:316` |
| 0.0% | 5.2ms | 0.0% | 0us | `renderCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:45` |
| 0.0% | 5.2ms | 0.0% | 3.0ms | `readCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:52` |
| 0.0% | 5.2ms | 0.0% | 1.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:948` |
| 0.0% | 5.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2440` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `isWorkNarration` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5008` |
| 0.0% | 5.2ms | 0.0% | 5.2ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1645` |
| 0.0% | 5.2ms | 0.0% | 1.2ms | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2066` |
| 0.0% | 5.1ms | 0.0% | 2.0ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4624` |
| 0.0% | 5.1ms | 0.0% | 5.1ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:551` |
| 0.0% | 5.0ms | 0.0% | 0us | `statusEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2803` |
| 0.0% | 5.0ms | 0.0% | 5.0ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1549` |
| 0.0% | 5.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10347` |
| 0.0% | 4.9ms | 0.0% | 3.6ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:703` |
| 0.0% | 4.8ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2468` |
| 0.0% | 4.8ms | 0.0% | 0us | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:513` |
| 0.0% | 4.8ms | 0.0% | 0us | `replay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2210` |
| 0.0% | 4.8ms | 0.0% | 0us | `AcpmuxDirectClient` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2064` |
| 0.0% | 4.8ms | 0.0% | 4.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10505` |
| 0.0% | 4.7ms | 0.0% | 3.7ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11945` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:42` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:69` |
| 0.0% | 4.6ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11910` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `markAgentProgressSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:106` |
| 0.0% | 4.6ms | 0.0% | 2.4ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:140` |
| 0.0% | 4.6ms | 0.0% | 0us | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:515` |
| 0.0% | 4.6ms | 0.0% | 4.6ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2185` |
| 0.0% | 4.5ms | 0.0% | 1.2ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:495` |
| 0.0% | 4.5ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10367` |
| 0.0% | 4.5ms | 0.0% | 1.2ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1357` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:955` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `isQuietThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:28` |
| 0.0% | 4.5ms | 0.0% | 3.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:871` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `Date` | `[native code]` |
| 0.0% | 4.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10678` |
| 0.0% | 4.5ms | 0.0% | 4.5ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1011` |
| 0.0% | 4.4ms | 0.0% | 1.2ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3917` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:377` |
| 0.0% | 4.4ms | 0.0% | 0us | `say` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:320` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:358` |
| 0.0% | 4.4ms | 0.0% | 924us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11975` |
| 0.0% | 4.4ms | 0.0% | 0us | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3789` |
| 0.0% | 4.4ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12002` |
| 0.0% | 4.4ms | 0.0% | 3.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:738` |
| 0.0% | 4.4ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4242` |
| 0.0% | 4.4ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2359` |
| 0.0% | 4.4ms | 0.0% | 3.3ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1496` |
| 0.0% | 4.4ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10810` |
| 0.0% | 4.4ms | 0.0% | 4.4ms | `sort` | `[native code]` |
| 0.0% | 4.4ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1379` |
| 0.0% | 4.3ms | 0.0% | 1.1ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1905` |
| 0.0% | 4.3ms | 0.0% | 3.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:119` |
| 0.0% | 4.3ms | 0.0% | 0us | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4877` |
| 0.0% | 4.3ms | 0.0% | 4.3ms | `gridScale` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:119` |
| 0.0% | 4.3ms | 0.0% | 0us | `isFinalAnswer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1871` |
| 0.0% | 4.3ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1787` |
| 0.0% | 4.2ms | 0.0% | 4.2ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1606` |
| 0.0% | 4.2ms | 0.0% | 0us | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4218` |
| 0.0% | 4.2ms | 0.0% | 0us | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:283` |
| 0.0% | 4.2ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:849` |
| 0.0% | 4.2ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11943` |
| 0.0% | 4.2ms | 0.0% | 0us | `outside` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2766` |
| 0.0% | 4.2ms | 0.0% | 3.1ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:129` |
| 0.0% | 4.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2897` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:506` |
| 0.0% | 4.1ms | 0.0% | 4.1ms | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2016` |
| 0.0% | 4.1ms | 0.0% | 0us | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3796` |
| 0.0% | 4.1ms | 0.0% | 3.0ms | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2866` |
| 0.0% | 4.1ms | 0.0% | 2.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 4.0ms | 0.0% | 0us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3968` |
| 0.0% | 4.0ms | 0.0% | 0us | `shape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4946` |
| 0.0% | 4.0ms | 0.0% | 0us | `codexRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4973` |
| 0.0% | 4.0ms | 0.0% | 1.0ms | `startsSession` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1415` |
| 0.0% | 4.0ms | 0.0% | 2.1ms | `stopRunning` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:827` |
| 0.0% | 4.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10061` |
| 0.0% | 4.0ms | 0.0% | 4.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2674` |
| 0.0% | 4.0ms | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2020` |
| 0.0% | 3.9ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9958` |
| 0.0% | 3.8ms | 0.0% | 3.8ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:31` |
| 0.0% | 3.7ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10411` |
| 0.0% | 3.7ms | 0.0% | 1.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4300` |
| 0.0% | 3.7ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11940` |
| 0.0% | 3.7ms | 0.0% | 1.1ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4633` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 3.6ms | 0.0% | 0us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:33` |
| 0.0% | 3.6ms | 0.0% | 3.6ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:305` |
| 0.0% | 3.6ms | 0.0% | 1.0ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` |
| 0.0% | 3.6ms | 0.0% | 1.2ms | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:857` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:170` |
| 0.0% | 3.5ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:5790` |
| 0.0% | 3.5ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9962` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `chatThread` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:8791` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2765` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4577` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:720` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2360` |
| 0.0% | 3.5ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2891` |
| 0.0% | 3.5ms | 0.0% | 2.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:998` |
| 0.0% | 3.5ms | 0.0% | 2.4ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4328` |
| 0.0% | 3.5ms | 0.0% | 3.5ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:32` |
| 0.0% | 3.4ms | 0.0% | 2.2ms | `performIteration` | `[native code]` |
| 0.0% | 3.4ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10714` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:30` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:48` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1647` |
| 0.0% | 3.4ms | 0.0% | 0us | `shows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4861` |
| 0.0% | 3.4ms | 0.0% | 0us | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:43` |
| 0.0% | 3.4ms | 0.0% | 0us | `currentLanguage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:79` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9919` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1935` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `noticeUnderFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1956` |
| 0.0% | 3.4ms | 0.0% | 0us | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1900` |
| 0.0% | 3.4ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4322` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:46` |
| 0.0% | 3.4ms | 0.0% | 1.2ms | `recordedPromptParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/inlinePrompt.ts:181` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10447` |
| 0.0% | 3.4ms | 0.0% | 0us | `paragraphs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:54` |
| 0.0% | 3.4ms | 0.0% | 2.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:54` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `noteReplace` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.4ms | 0.0% | 2.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12021` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `isRetryablePrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 3.4ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:116` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:563` |
| 0.0% | 3.4ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11927` |
| 0.0% | 3.4ms | 0.0% | 0us | `publishedSubagentViews` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:15979` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `MessagePlacement` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 3.4ms | 0.0% | 3.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:751` |
| 0.0% | 3.4ms | 0.0% | 2.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11977` |
| 0.0% | 3.3ms | 0.0% | 1.0ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4210` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:44` |
| 0.0% | 3.3ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:853` |
| 0.0% | 3.3ms | 0.0% | 2.1ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4831` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `min` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `publish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:22` |
| 0.0% | 3.3ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:928` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `withTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:66` |
| 0.0% | 3.3ms | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4256` |
| 0.0% | 3.3ms | 0.0% | 2.3ms | `prevDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2889` |
| 0.0% | 3.3ms | 0.0% | 2.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:714` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:674` |
| 0.0% | 3.3ms | 0.0% | 2.1ms | `memberOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:171` |
| 0.0% | 3.3ms | 0.0% | 0us | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:178` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11984` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `delete` | `[native code]` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `firstToken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/actionTrace.ts:215` |
| 0.0% | 3.3ms | 0.0% | 2.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4429` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `hiddenInBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:66` |
| 0.0% | 3.3ms | 0.0% | 0us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:557` |
| 0.0% | 3.3ms | 0.0% | 3.3ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:201` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:30` |
| 0.0% | 3.2ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:390` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `rowMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:230` |
| 0.0% | 3.2ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11887` |
| 0.0% | 3.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2767` |
| 0.0% | 3.2ms | 0.0% | 0us | `note` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4555` |
| 0.0% | 3.2ms | 0.0% | 0us | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4570` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11951` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 3.2ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11930` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:253` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/layoutCases.ts:131` |
| 0.0% | 3.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2549` |
| 0.0% | 3.2ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11997` |
| 0.0% | 3.2ms | 0.0% | 0us | `member` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:65` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:9` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1644` |
| 0.0% | 3.2ms | 0.0% | 2.2ms | `withRetry` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` |
| 0.0% | 3.2ms | 0.0% | 1.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:432` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2867` |
| 0.0% | 3.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2428` |
| 0.0% | 3.2ms | 0.0% | 0us | `shownQueue` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13920` |
| 0.0% | 3.2ms | 0.0% | 0us | `offersShown` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/offer/offersShown.ts:19` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:203` |
| 0.0% | 3.2ms | 0.0% | 0us | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:8` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g` | `[native code]` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:510` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11861` |
| 0.0% | 3.2ms | 0.0% | 3.2ms | `note` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:19` |
| 0.0% | 3.2ms | 0.0% | 0us | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:335` |
| 0.0% | 3.2ms | 0.0% | 0us | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1946` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11912` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:354` |
| 0.0% | 3.1ms | 0.0% | 999us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:383` |
| 0.0% | 3.1ms | 0.0% | 2.0ms | `lateSteersLast` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1823` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12004` |
| 0.0% | 3.1ms | 0.0% | 2.0ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9577` |
| 0.0% | 3.1ms | 0.0% | 2.1ms | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:166` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `isArray` | `[native code]` |
| 0.0% | 3.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9925` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `LINE` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 3.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2935` |
| 0.0% | 3.1ms | 0.0% | 0us | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:96` |
| 0.0% | 3.1ms | 0.0% | 0us | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:243` |
| 0.0% | 3.1ms | 0.0% | 0us | `turnArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1376` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:38` |
| 0.0% | 3.1ms | 0.0% | 3.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:275` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `split` | `[native code]` |
| 0.0% | 3.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11872` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:176` |
| 0.0% | 3.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10471` |
| 0.0% | 3.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` |
| 0.0% | 3.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3016` |
| 0.0% | 3.0ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:727` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `startsWith` | `[native code]` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `isVisiblyEmptyMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 3.0ms | 0.0% | 3.0ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:469` |
| 0.0% | 3.0ms | 0.0% | 1.8ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10279` |
| 0.0% | 2.9ms | 0.0% | 2.9ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:414` |
| 0.0% | 2.9ms | 0.0% | 0us | `isStatusRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2748` |
| 0.0% | 2.8ms | 0.0% | 2.8ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` |
| 0.0% | 2.8ms | 0.0% | 1.8ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2919` |
| 0.0% | 2.6ms | 0.0% | 0us | `add` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/documentPump.ts:36` |
| 0.0% | 2.6ms | 0.0% | 0us | `addChatRowsHost` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/receiver.ts:48` |
| 0.0% | 2.6ms | 0.0% | 0us | `ChatSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts:103` |
| 0.0% | 2.5ms | 0.0% | 1.2ms | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:127` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:29` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2543` |
| 0.0% | 2.5ms | 0.0% | 0us | `withoutHatEnds` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:157` |
| 0.0% | 2.5ms | 0.0% | 0us | `foldBackgroundRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:166` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:487` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `answeredInChat` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts` |
| 0.0% | 2.5ms | 0.0% | 2.5ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:426` |
| 0.0% | 2.5ms | 0.0% | 1.3ms | `latestRunSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4922` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1389` |
| 0.0% | 2.4ms | 0.0% | 1.2ms | `foldBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` |
| 0.0% | 2.4ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1452` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3343` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2039` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11717` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:656` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11954` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.4ms | 0.0% | 1.1ms | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:32` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:623` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `isPullRequestCommand` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:169` |
| 0.0% | 2.4ms | 0.0% | 0us | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:18` |
| 0.0% | 2.4ms | 0.0% | 1.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:805` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `checkIntegrity` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:73` |
| 0.0% | 2.4ms | 0.0% | 1.3ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2719` |
| 0.0% | 2.4ms | 0.0% | 1.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:334` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4827` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1619` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1544` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:689` |
| 0.0% | 2.4ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:975` |
| 0.0% | 2.4ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2781` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:952` |
| 0.0% | 2.4ms | 0.0% | 0us | `renderRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3359` |
| 0.0% | 2.4ms | 0.0% | 2.4ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:287` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:20` |
| 0.0% | 2.3ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4330` |
| 0.0% | 2.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10354` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11696` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `foldOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.3ms | 0.0% | 0us | `foldsInOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5197` |
| 0.0% | 2.3ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4438` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:519` |
| 0.0% | 2.3ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2362` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:530` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:208` |
| 0.0% | 2.3ms | 0.0% | 0us | `provenanceNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:197` |
| 0.0% | 2.3ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:558` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:428` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12006` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:462` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `entries` | `[native code]` |
| 0.0% | 2.3ms | 0.0% | 1.1ms | `earlierRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4828` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:634` |
| 0.0% | 2.3ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12019` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `nativeBefore` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:17297` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `wantUnder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:508` |
| 0.0% | 2.3ms | 0.0% | 0us | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:21` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11981` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10890` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `isWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1786` |
| 0.0% | 2.3ms | 0.0% | 2.3ms | `freshLayoutArrays` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.2ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11911` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:601` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.0% | 2.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10889` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4430` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `test` | `[native code]` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.2ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:846` |
| 0.0% | 2.2ms | 0.0% | 1.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:736` |
| 0.0% | 2.2ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:922` |
| 0.0% | 2.2ms | 0.0% | 987us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:525` |
| 0.0% | 2.2ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2434` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10016` |
| 0.0% | 2.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2930` |
| 0.0% | 2.2ms | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4193` |
| 0.0% | 2.2ms | 0.0% | 0us | `transcriptLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:45` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `isEditCard` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.2ms | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2018` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11891` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `reduceLiveState` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 2.2ms | 0.0% | 0us | `showsTimestamp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:31` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3480` |
| 0.0% | 2.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10765` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `keys` | `[native code]` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:363` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11753` |
| 0.0% | 2.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10721` |
| 0.0% | 2.2ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11966` |
| 0.0% | 2.2ms | 0.0% | 0us | `node:readline` | `node:readline:11` |
| 0.0% | 2.2ms | 0.0% | 0us | `internal:readline/emitKeypressEvents` | `internal:readline/emitKeypressEvents:2` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 2.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10492` |
| 0.0% | 2.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9909` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:791` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:527` |
| 0.0% | 2.2ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5018` |
| 0.0% | 2.2ms | 0.0% | 0us | `noticeOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:81` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:767` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i` | `[native code]` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4432` |
| 0.0% | 2.2ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10478` |
| 0.0% | 2.2ms | 0.0% | 0us | `visit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:29` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `hasMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:6` |
| 0.0% | 2.2ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10486` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `textOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:230` |
| 0.0% | 2.2ms | 0.0% | 2.2ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:127` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `gridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1903` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:289` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12024` |
| 0.0% | 2.1ms | 0.0% | 0us | `ownSteerIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4015` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `opensTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.1ms | 0.0% | 0us | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4165` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4990` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11995` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `followWindow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:70` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:82` |
| 0.0% | 2.1ms | 0.0% | 0us | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2949` |
| 0.0% | 2.1ms | 0.0% | 971us | `withoutReadWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3749` |
| 0.0% | 2.1ms | 0.0% | 0us | `shapeLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3788` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4203` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:177` |
| 0.0% | 2.1ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12011` |
| 0.0% | 2.1ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11915` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `lastWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:153` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:499` |
| 0.0% | 2.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2398` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10970` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3350` |
| 0.0% | 2.1ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:82` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:42` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10995` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2310` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `landSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11424` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:292` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1105` |
| 0.0% | 2.1ms | 0.0% | 0us | `bgDoneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts:22` |
| 0.0% | 2.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10278` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:371` |
| 0.0% | 2.1ms | 0.0% | 0us | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:285` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:384` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:299` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:530` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1349` |
| 0.0% | 2.1ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11928` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `deref` | `[native code]` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:502` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `end` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:380` |
| 0.0% | 2.1ms | 0.0% | 987us | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4243` |
| 0.0% | 2.1ms | 0.0% | 1.1ms | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11172` |
| 0.0% | 2.1ms | 0.0% | 0us | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:156` |
| 0.0% | 2.1ms | 0.0% | 2.1ms | `base` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:133` |
| 0.0% | 2.0ms | 0.0% | 0us | `onlyQuietThoughts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:3459` |
| 0.0% | 2.0ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2403` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `replace` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 0us | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3544` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3544` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:352` |
| 0.0% | 2.0ms | 0.0% | 0us | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1958` |
| 0.0% | 2.0ms | 0.0% | 0us | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4572` |
| 0.0% | 2.0ms | 0.0% | 932us | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:32` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:449` |
| 0.0% | 2.0ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10982` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `turnCopyParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:27` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10682` |
| 0.0% | 2.0ms | 0.0% | 0us | `toolDiffs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:31` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `clearTimeout` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 2.0ms | 0.0% | 1.0ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4678` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `unwrap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:231` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:559` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:252` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 2.0ms | 0.0% | 0us | `delete` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:550` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `Symbol` | `[native code]` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:192` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11899` |
| 0.0% | 2.0ms | 0.0% | 1.0ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:145` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isStepRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 2.0ms | 0.0% | 0us | `keepsRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4548` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `emit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11609` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3580` |
| 0.0% | 2.0ms | 0.0% | 1.0ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11710` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2270` |
| 0.0% | 2.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9959` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `isTurnPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 2.0ms | 0.0% | 0us | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:305` |
| 0.0% | 2.0ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11976` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `chunked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:47` |
| 0.0% | 2.0ms | 0.0% | 983us | `foldsAsWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2168` |
| 0.0% | 2.0ms | 0.0% | 2.0ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1620` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `awaitsPermission` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 1.9ms | 0.0% | 0us | `continuationStart` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4248` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2551` |
| 0.0% | 1.9ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2436` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `read` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:186` |
| 0.0% | 1.9ms | 0.0% | 961us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4206` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `values` | `[native code]` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:374` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `markOneRowChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:31` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:831` |
| 0.0% | 1.9ms | 0.0% | 1.9ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2763` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `carryOpenCalls` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9576` |
| 0.0% | 1.8ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11989` |
| 0.0% | 1.8ms | 0.0% | 926us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10989` |
| 0.0% | 1.8ms | 0.0% | 1.8ms | `isWorkedLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2014` |
| 0.0% | 1.4ms | 0.0% | 1.4ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:56` |
| 0.0% | 1.4ms | 0.0% | 1.4ms | `liveLineFrame` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:123` |
| 0.0% | 1.4ms | 0.0% | 1.4ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:425` |
| 0.0% | 1.3ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11043` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:105` |
| 0.0% | 1.3ms | 0.0% | 0us | `livesUnderHeader` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4147` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:429` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3584` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `backgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.3ms | 0.0% | 0us | `laneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts:317` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `exec` | `[native code]` |
| 0.0% | 1.3ms | 0.0% | 0us | `firstDateUnchanged` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:597` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `turnWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:137` |
| 0.0% | 1.3ms | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4319` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:181` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `drawsNothing` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2863` |
| 0.0% | 1.3ms | 0.0% | 1.3ms | `rowAirLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:37` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `noticeBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:217` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `noteChange` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:468` |
| 0.0% | 1.2ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11738` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/(?<!\S)(?:--body(?:-file)?\|--title\|-b\|-t)(?:=\|\s+)((?:\\[\s\S]\|"(?:[^"\\]\|\\.)*"\|'[^']*'\|[^\s\\;&\|()"'])+)/g` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 0us | `liveStepGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:91` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:75` |
| 0.0% | 1.2ms | 0.0% | 0us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:380` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `markRecovered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4351` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:938` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `retainVisibleReplies` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:542` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:116` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:623` |
| 0.0% | 1.2ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:858` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `copyLayoutRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `ownSteerIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4060` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foregroundAgents` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4606` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1806` |
| 0.0% | 1.2ms | 0.0% | 0us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4376` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sameMembers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:283` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:877` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4441` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `bareWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shownAgentNames` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1996` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4252` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2038` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `followWindow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2494` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveShellLabel` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10737` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:400` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `compactedSteer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `readMcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:66` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:87` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3978` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4578` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:387` |
| 0.0% | 1.2ms | 0.0% | 0us | `(module)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/scripts/chat-sim.ts:685` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `summarize` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:518` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11924` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:368` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12035` |
| 0.0% | 1.2ms | 0.0% | 0us | `say` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:321` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `checkIntegrity` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1411` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1409` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `hatSaysEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `preserveScrollAnchorTop` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/scrollAnchor.ts:84` |
| 0.0% | 1.2ms | 0.0% | 0us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:614` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `firstVisible` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/scrollAnchor.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `hatSaysEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:144` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1547` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4315` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:693` |
| 0.0% | 1.2ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:195` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11031` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `exitCode` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3581` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:267` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4196` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10477` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:443` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11708` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:841` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:397` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `steadyRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1595` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11023` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:526` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11014` |
| 0.0% | 1.2ms | 0.0% | 0us | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1797` |
| 0.0% | 1.2ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1797` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3848` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:800` |
| 0.0% | 1.2ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:436` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `trimmed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:1085` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:386` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:441` |
| 0.0% | 1.2ms | 0.0% | 0us | `answeredInChat` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9709` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4246` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `keepsReplyRoom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2738` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10667` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4414` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `headsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1938` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2610` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `receivedAgentMessages` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4172` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1461` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:909` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4844` |
| 0.0% | 1.2ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11742` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `at` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:766` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2431` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `foldsAsWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.2ms | 0.0% | 0us | `claudeInPlace` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:67` |
| 0.0% | 1.2ms | 0.0% | 0us | `turnFoldStyle` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:70` |
| 0.0% | 1.2ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2724` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4324` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `drawnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3650` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `activityFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:403` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:434` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11119` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `sinceAboveWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1659` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `ownerRecord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:318` |
| 0.0% | 1.2ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:581` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4195` |
| 0.0% | 1.2ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11983` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `promptRoot` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18130` |
| 0.0% | 1.2ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10531` |
| 0.0% | 1.2ms | 0.0% | 0us | `paragraphs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:53` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:746` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isVisiblyEmptyText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:8` |
| 0.0% | 1.2ms | 0.0% | 0us | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:604` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `splice` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2496` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `isSendRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:226` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i` | `[native code]` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1566` |
| 0.0% | 1.2ms | 0.0% | 1.2ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:58` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2282` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `footerWorkingGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:308` |
| 0.0% | 1.1ms | 0.0% | 0us | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:348` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `readMember` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:71` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `answeringPerson` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1361` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10488` |
| 0.0% | 1.1ms | 0.0% | 0us | `unsentTaken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13260` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:916` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:833` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3914` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:348` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `advance` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:311` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `memberKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:94` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `offerResult` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:59` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/^\d+$/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `finish` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:45` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `openSpans` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:43` |
| 0.0% | 1.1ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1488` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:728` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4275` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `lineOriginOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:125` |
| 0.0% | 1.1ms | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:449` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `prefixFlatMap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `staysOut` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3440` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:533` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `steps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4908` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1446` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isFailed` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:954` |
| 0.0% | 1.1ms | 0.0% | 0us | `repliesIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2067` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:633` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveGapLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:156` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeThoughts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `tailGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:392` |
| 0.0% | 1.1ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` |
| 0.0% | 1.1ms | 0.0% | 0us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:376` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:879` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `topsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11922` |
| 0.0% | 1.1ms | 0.0% | 0us | `paragraphs` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:55` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `/^(turn_end\|turn_result\|status ready)$/` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `incomingContext` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `cutLongRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:40` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:91` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:77` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11022` |
| 0.0% | 1.1ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11950` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` |
| 0.0% | 1.1ms | 0.0% | 0us | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4635` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `canonicalOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:165` |
| 0.0% | 1.1ms | 0.0% | 0us | `inputPath` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:62` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:28` |
| 0.0% | 1.1ms | 0.0% | 0us | `umbrellaSteers` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5202` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3528` |
| 0.0% | 1.1ms | 0.0% | 0us | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4059` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `runParts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:54` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `newTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:121` |
| 0.0% | 1.1ms | 0.0% | 0us | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:135` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(module)` | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/marked/lib/marked.esm.js:38` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10584` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2988` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `supersededFooters` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3527` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:205` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `promptEndsBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:1913` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9925` |
| 0.0% | 1.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3006` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `foldTailTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3042` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2929` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:421` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveCompaction` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4417` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10487` |
| 0.0% | 1.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2606` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:605` |
| 0.0% | 1.1ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12015` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `liveLineFrame` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:122` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `list` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts:104` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3991` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:201` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `sinceAboveWorked` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `topsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1910` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10891` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:392` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4310` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:419` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10729` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `idleCompactingLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `lineCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10941` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `takeChangedProgress` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:90` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:267` |
| 0.0% | 1.1ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2963` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:282` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:359` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `prompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:148` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `steeredLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4372` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10509` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `trim` | `[native code]` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `pasteRanges` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/promptCollapse.ts:93` |
| 0.0% | 1.1ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5014` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:126` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:737` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10836` |
| 0.0% | 1.1ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10680` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10990` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `readSummaryCheckpoint` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/changes/turnCheckpointSource.ts:18` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2759` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:747` |
| 0.0% | 1.1ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:199` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `settingArms` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts:62` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:603` |
| 0.0% | 1.1ms | 0.0% | 0us | `wallSpan` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:168` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `sentByChief` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `mcpCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:56` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2568` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11988` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `listGrouped` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts:110` |
| 0.0% | 1.1ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12016` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `nextSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `node:events` | `node:events:577` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5015` |
| 0.0% | 1.1ms | 0.0% | 0us | `internal:readline/interface` | `internal:readline/interface:36` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `heightAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `firstToken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/actionTrace.ts` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `foldOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:218` |
| 0.0% | 1.1ms | 0.0% | 1.1ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:332` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:208` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptCountAwaited` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `replay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2215` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10476` |
| 0.0% | 1.0ms | 0.0% | 0us | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4560` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `steeredAsk` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11726` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `approvedPlanOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/approvedPlan.ts:17` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4286` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:353` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9926` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `endedTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sameShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1646` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4629` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11990` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `currentLanguage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3908` |
| 0.0% | 1.0ms | 0.0% | 0us | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:298` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `with` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isToolDiscoveryNoise` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:11` |
| 0.0% | 1.0ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `noteNotRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:128` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `noteReadWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11823` |
| 0.0% | 1.0ms | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11894` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withSubagentLines` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:441` |
| 0.0% | 1.0ms | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1973` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3012` |
| 0.0% | 1.0ms | 0.0% | 0us | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:605` |
| 0.0% | 1.0ms | 0.0% | 0us | `get` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:25` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:180` |
| 0.0% | 1.0ms | 0.0% | 0us | `foldedRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:178` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `pullRequestRowKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:449` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2760` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:616` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:685` |
| 0.0% | 1.0ms | 0.0% | 0us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:647` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `firstDateUnchanged` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:960` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `createSimulation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:255` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `keptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:100` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10853` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `experimentArm` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:97` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `replyFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `visibleToolItems` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:23` |
| 0.0% | 1.0ms | 0.0% | 0us | `noticeBody` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:218` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `prevDrawnRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldMessageRuns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:259` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11973` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:788` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10288` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9370` |
| 0.0% | 1.0ms | 0.0% | 0us | `endedBackgroundTurns` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3261` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `endsDrawingRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compound` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:128` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compactPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4454` |
| 0.0% | 1.0ms | 0.0% | 0us | `headsOwnTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4459` |
| 0.0% | 1.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2663` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `withSender` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:389` |
| 0.0% | 1.0ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11723` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `formerNamesOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sessionList.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:408` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldedRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:171` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `cachedToolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:621` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `afterHead` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:69` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `drawnAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9931` |
| 0.0% | 1.0ms | 0.0% | 0us | `withoutRelayLabelOfMessage` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:98` |
| 0.0% | 1.0ms | 0.0% | 0us | `incomingPrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:364` |
| 0.0% | 1.0ms | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2023` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isLiveThought` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1892` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sessionUpdate` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/records.ts` |
| 0.0% | 1.0ms | 0.0% | 0us | `isStepRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1879` |
| 0.0% | 1.0ms | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:931` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `markTranscriptSummaryVersion` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:440` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isIncomingRunLine` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2867` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `transcriptGap` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:332` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `workKey` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3352` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stuckAttention` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/loopEpisode.ts:35` |
| 0.0% | 1.0ms | 0.0% | 0us | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11761` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `/"(?:[^"\\]\|\\.)*"\|'[^']*'/g` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `noteKeptPrefix` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:45` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `matchAll` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 0us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:301` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11108` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `stringify` | `[native code]` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:757` |
| 0.0% | 1.0ms | 0.0% | 0us | `mergeToolItem` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:187` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10601` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `unsentTaken` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13259` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `readWord` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:534` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isLineRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `publishedSummary` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11686` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `putOrder` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:48` |
| 0.0% | 1.0ms | 0.0% | 0us | `set` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:309` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `dropOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:589` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9487` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `notedLiveShape` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3671` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:106` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10694` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `compactionRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:622` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnChangedFiles` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:371` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2879` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10583` |
| 0.0% | 1.0ms | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10665` |
| 0.0% | 1.0ms | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2723` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2766` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isRetryablePrompt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:258` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `reduceRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:425` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isEdit` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:359` |
| 0.0% | 1.0ms | 0.0% | 0us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1458` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4404` |
| 0.0% | 1.0ms | 0.0% | 0us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:98` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:933` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `turnTotals` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11274` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `foldSegments` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1948` |
| 0.0% | 1.0ms | 0.0% | 0us | `toolEnd` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:503` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `update` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:37` |
| 0.0% | 1.0ms | 0.0% | 0us | `longRun` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:850` |
| 0.0% | 1.0ms | 0.0% | 0us | `citeBackground` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9475` |
| 0.0% | 1.0ms | 0.0% | 0us | `tool` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:494` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `isButtonFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4268` |
| 0.0% | 1.0ms | 0.0% | 1.0ms | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:448` |
| 0.0% | 998us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9949` |
| 0.0% | 997us | 0.0% | 997us | `sendingTo` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 997us | 0.0% | 997us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1445` |
| 0.0% | 997us | 0.0% | 997us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:82` |
| 0.0% | 996us | 0.0% | 996us | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:97` |
| 0.0% | 996us | 0.0% | 996us | `isLiveStep` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 996us | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2022` |
| 0.0% | 995us | 0.0% | 995us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:749` |
| 0.0% | 994us | 0.0% | 994us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1520` |
| 0.0% | 992us | 0.0% | 992us | `views` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:917` |
| 0.0% | 992us | 0.0% | 992us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2546` |
| 0.0% | 991us | 0.0% | 991us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10373` |
| 0.0% | 990us | 0.0% | 990us | `/\s+/` | `[native code]` |
| 0.0% | 989us | 0.0% | 0us | `think` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4562` |
| 0.0% | 989us | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:630` |
| 0.0% | 988us | 0.0% | 0us | `textFromContent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:288` |
| 0.0% | 988us | 0.0% | 988us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3443` |
| 0.0% | 988us | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:260` |
| 0.0% | 988us | 0.0% | 988us | `spanTimes` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:83` |
| 0.0% | 984us | 0.0% | 984us | `liveWait` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4631` |
| 0.0% | 981us | 0.0% | 981us | `repliesOnly` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1681` |
| 0.0% | 981us | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2536` |
| 0.0% | 980us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10679` |
| 0.0% | 976us | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4434` |
| 0.0% | 976us | 0.0% | 976us | `markBackgroundCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11154` |
| 0.0% | 975us | 0.0% | 975us | `sessionEntryList` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11633` |
| 0.0% | 974us | 0.0% | 974us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3849` |
| 0.0% | 973us | 0.0% | 973us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10943` |
| 0.0% | 973us | 0.0% | 973us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1999` |
| 0.0% | 972us | 0.0% | 972us | `runningCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 0.0% | 972us | 0.0% | 972us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10876` |
| 0.0% | 971us | 0.0% | 971us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12014` |
| 0.0% | 971us | 0.0% | 971us | `keepOrdered` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:343` |
| 0.0% | 971us | 0.0% | 971us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10028` |
| 0.0% | 970us | 0.0% | 970us | `rowFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:424` |
| 0.0% | 970us | 0.0% | 0us | `layoutConversation` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4437` |
| 0.0% | 970us | 0.0% | 0us | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4866` |
| 0.0% | 970us | 0.0% | 970us | `trimPreparedRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 970us | 0.0% | 970us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2577` |
| 0.0% | 970us | 0.0% | 970us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10746` |
| 0.0% | 970us | 0.0% | 970us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:786` |
| 0.0% | 969us | 0.0% | 969us | `isSendRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 0.0% | 969us | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2519` |
| 0.0% | 968us | 0.0% | 968us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11191` |
| 0.0% | 967us | 0.0% | 967us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 967us | 0.0% | 0us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3362` |
| 0.0% | 967us | 0.0% | 967us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1968` |
| 0.0% | 966us | 0.0% | 966us | `publishRowSeq` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:104` |
| 0.0% | 966us | 0.0% | 0us | `sorted` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:915` |
| 0.0% | 964us | 0.0% | 0us | `ChatRowsHost` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/host.ts:67` |
| 0.0% | 964us | 0.0% | 964us | `getRandomValues` | `[native code]` |
| 0.0% | 964us | 0.0% | 0us | `ChatSource` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts:101` |
| 0.0% | 964us | 0.0% | 0us | `chatRowsNamer` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/host.ts:26` |
| 0.0% | 963us | 0.0% | 963us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3839` |
| 0.0% | 962us | 0.0% | 962us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11035` |
| 0.0% | 961us | 0.0% | 961us | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:394` |
| 0.0% | 960us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10493` |
| 0.0% | 959us | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11969` |
| 0.0% | 957us | 0.0% | 0us | `shellCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:7` |
| 0.0% | 957us | 0.0% | 957us | `node:fs` | `node:fs:538` |
| 0.0% | 957us | 0.0% | 957us | `subsessionCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts` |
| 0.0% | 954us | 0.0% | 954us | `liveClock` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4552` |
| 0.0% | 953us | 0.0% | 953us | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:382` |
| 0.0% | 952us | 0.0% | 952us | `codexLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4402` |
| 0.0% | 952us | 0.0% | 0us | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2195` |
| 0.0% | 951us | 0.0% | 951us | `rowAirLook` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.0% | 950us | 0.0% | 0us | `keepsReplyRoom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2735` |
| 0.0% | 950us | 0.0% | 950us | `liveFoldHidesWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` |
| 0.0% | 950us | 0.0% | 950us | `isBeforeFooter` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2741` |
| 0.0% | 945us | 0.0% | 945us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:436` |
| 0.0% | 943us | 0.0% | 943us | `endedTail` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3206` |
| 0.0% | 943us | 0.0% | 0us | `shapeLiveRows` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3923` |
| 0.0% | 942us | 0.0% | 942us | `autoSessionOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/autoSession/autoSession.ts:53` |
| 0.0% | 940us | 0.0% | 940us | `record` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:112` |
| 0.0% | 939us | 0.0% | 939us | `liveWrapUp` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3844` |
| 0.0% | 939us | 0.0% | 939us | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4997` |
| 0.0% | 938us | 0.0% | 938us | `subagentsLeft` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1358` |
| 0.0% | 938us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10059` |
| 0.0% | 938us | 0.0% | 938us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:936` |
| 0.0% | 938us | 0.0% | 938us | `shapedLiveTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` |
| 0.0% | 936us | 0.0% | 0us | `namedIn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:873` |
| 0.0% | 936us | 0.0% | 0us | `replay` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2214` |
| 0.0% | 935us | 0.0% | 935us | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:468` |
| 0.0% | 934us | 0.0% | 934us | `callText` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:133` |
| 0.0% | 932us | 0.0% | 932us | `settleNextSteps` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1166` |
| 0.0% | 930us | 0.0% | 930us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:511` |
| 0.0% | 929us | 0.0% | 0us | `withoutDrafts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3583` |
| 0.0% | 928us | 0.0% | 928us | `isPlumbingCall` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 928us | 0.0% | 0us | `rowEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2948` |
| 0.0% | 928us | 0.0% | 928us | `footerEdge` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 0.0% | 928us | 0.0% | 928us | `out` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` |
| 0.0% | 928us | 0.0% | 0us | `answerAt` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1799` |
| 0.0% | 927us | 0.0% | 927us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10978` |
| 0.0% | 927us | 0.0% | 927us | `afterSends` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4495` |
| 0.0% | 926us | 0.0% | 926us | `check` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:699` |
| 0.0% | 925us | 0.0% | 0us | `mergeThoughts` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:39` |
| 0.0% | 925us | 0.0% | 925us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 925us | 0.0% | 0us | `drawsNoWork` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5151` |
| 0.0% | 924us | 0.0% | 924us | `(anonymous)` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1972` |
| 0.0% | 924us | 0.0% | 0us | `topsIncomingTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1913` |
| 0.0% | 923us | 0.0% | 923us | `max` | `[native code]` |
| 0.0% | 923us | 0.0% | 923us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:770` |
| 0.0% | 921us | 0.0% | 921us | `lex` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:514` |
| 0.0% | 917us | 0.0% | 0us | `emitNow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12007` |
| 0.0% | 917us | 0.0% | 917us | `shapedTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1403` |
| 0.0% | 917us | 0.0% | 0us | `isStepRow` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1878` |
| 0.0% | 916us | 0.0% | 0us | `promptOf` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:432` |
| 0.0% | 915us | 0.0% | 915us | `isTakeaway` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4996` |
| 0.0% | 913us | 0.0% | 913us | `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` | `[native code]` |
| 0.0% | 913us | 0.0% | 0us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:303` |
| 0.0% | 912us | 0.0% | 912us | `backgroundTask` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:97` |
| 0.0% | 912us | 0.0% | 912us | `stopSeesTurnOpen` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 0.0% | 912us | 0.0% | 0us | `reduceEvent` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10577` |
| 0.0% | 911us | 0.0% | 911us | `turnViewFrom` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:981` |
| 0.0% | 906us | 0.0% | 906us | `reduce` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.0% | 906us | 0.0% | 0us | `shapeTurn` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2488` |
| 0.0% | 904us | 0.0% | 904us | `toolFindings` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:196` |
| 0.0% | 903us | 0.0% | 903us | `isReply` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts` |
| 0.0% | 902us | 0.0% | 902us | `laneNotice` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts` |
| 0.0% | 902us | 0.0% | 0us | `repliesInFold` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1919` |
| 0.0% | 899us | 0.0% | 0us | `rowGridMark` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2026` |
| 0.0% | 899us | 0.0% | 899us | `isStatusKind` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2755` |
| 0.0% | 897us | 0.0% | 897us | `simpleCommands` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:427` |
| 0.0% | 897us | 0.0% | 897us | `harnessIntoStretches` | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2186` |

## Function Details

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:654` | Self: 24.4% (3.23s) | Total: 24.4% (3.24s) | Samples: 2883

**Called by:**
- `(anonymous)` (2888)

**Calls:**
- `set` (5)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:608` | Self: 10.1% (1.34s) | Total: 10.1% (1.34s) | Samples: 1199

**Called by:**
- `(anonymous)` (1201)

**Calls:**
- `add` (2)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:606` | Self: 9.6% (1.27s) | Total: 12.0% (1.60s) | Samples: 1131

**Called by:**
- `(anonymous)` (1427)

**Calls:**
- `rowFrameKey` (261)
- `rowFrameKey` (35)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:627` | Self: 9.3% (1.24s) | Total: 18.2% (2.41s) | Samples: 1115

**Called by:**
- `(anonymous)` (2158)

**Calls:**
- `isLive` (844)
- `isLive` (197)
- `has` (2)

### `isLive`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 7.1% (951.9ms) | Total: 7.1% (951.9ms) | Samples: 845

**Called by:**
- `check` (844)
- `check` (1)

### `rowFrameKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 2.1% (290.0ms) | Total: 2.1% (290.0ms) | Samples: 261

**Called by:**
- `check` (261)

### `isLive`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:216` | Self: 1.6% (221.1ms) | Total: 1.6% (221.1ms) | Samples: 200

**Called by:**
- `check` (197)
- `check` (2)
- `check` (1)

### `ownTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:623` | Self: 1.6% (213.2ms) | Total: 1.6% (213.2ms) | Samples: 190

**Called by:**
- `(anonymous)` (190)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:913` | Self: 1.5% (208.1ms) | Total: 1.5% (208.1ms) | Samples: 183

**Called by:**
- `emitNow` (183)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:364` | Self: 1.3% (177.1ms) | Total: 1.3% (178.3ms) | Samples: 158

**Called by:**
- `(anonymous)` (159)

**Calls:**
- `layoutConversation` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:365` | Self: 1.2% (168.1ms) | Total: 1.2% (169.3ms) | Samples: 152

**Called by:**
- `(anonymous)` (153)

**Calls:**
- `entries` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:956` | Self: 1.0% (138.2ms) | Total: 1.0% (141.4ms) | Samples: 122

**Called by:**
- `advance` (125)

**Calls:**
- `push` (3)

### `copyDataProperties`
`[native code]` | Self: 1.0% (133.6ms) | Total: 1.0% (133.6ms) | Samples: 122

**Called by:**
- `(anonymous)` (42)
- `appendThought` (9)
- `check` (5)
- `shapeLiveRows` (4)
- `appendThought` (4)
- `emitNow` (3)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `check` (2)
- `emitNow` (2)
- `reduceEvent` (2)
- `emitNow` (2)
- `reduceEvent` (2)
- `emitNow` (1)
- `shapeTurn` (1)
- `turnViewFrom` (1)
- `emitNow` (1)
- `emitNow` (1)
- `publishedSummary` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `(anonymous)` (1)
- `reduceEvent` (1)
- `promptOf` (1)
- `reduceEvent` (1)
- `mergeToolItem` (1)
- `layoutConversation` (1)
- `shapeTurn` (1)
- `emitNow` (1)
- `reduceEvent` (1)
- `publishedSummary` (1)
- `reduceEvent` (1)
- `backgroundTask` (1)
- `emitNow` (1)
- `shapeTurn` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `reduceEvent` (1)
- `shapeTurn` (1)
- `layoutConversation` (1)
- `emitNow` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:424` | Self: 0.9% (131.1ms) | Total: 0.9% (131.1ms) | Samples: 118

**Called by:**
- `(anonymous)` (118)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:630` | Self: 0.9% (124.3ms) | Total: 0.9% (131.2ms) | Samples: 113

**Called by:**
- `(anonymous)` (119)

**Calls:**
- `get` (6)

### `slice`
`[native code]` | Self: 0.8% (117.6ms) | Total: 0.8% (117.6ms) | Samples: 105

**Called by:**
- `turnViewFrom` (38)
- `turnViewFrom` (21)
- `turnViewFrom` (19)
- `turnViewFrom` (15)
- `retainVisibleReplies` (6)
- `turnViewFrom` (5)
- `runIn` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:604` | Self: 0.8% (109.3ms) | Total: 0.8% (109.3ms) | Samples: 98

**Called by:**
- `(anonymous)` (98)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:607` | Self: 0.7% (105.7ms) | Total: 0.8% (108.9ms) | Samples: 95

**Called by:**
- `(anonymous)` (98)

**Calls:**
- `has` (3)

### `set`
`[native code]` | Self: 0.6% (84.8ms) | Total: 0.6% (84.8ms) | Samples: 77

**Called by:**
- `copyLayoutRows` (21)
- `copyLayoutRows` (21)
- `copyLayoutRows` (14)
- `copyLayoutRows` (10)
- `check` (5)
- `(anonymous)` (3)
- `set` (1)
- `check` (1)
- `check` (1)

### `node:fs`
`node:fs:2` | Self: 0.6% (83.1ms) | Total: 0.6% (83.1ms) | Samples: 1

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4073` | Self: 0.6% (80.2ms) | Total: 0.6% (80.2ms) | Samples: 70

**Called by:**
- `layoutConversation` (70)

### `backgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11180` | Self: 0.6% (79.6ms) | Total: 0.6% (79.6ms) | Samples: 72

**Called by:**
- `markBackgroundCall` (72)

### `subarray`
`[native code]` | Self: 0.5% (78.1ms) | Total: 0.5% (78.1ms) | Samples: 69

**Called by:**
- `copyLayoutRows` (28)
- `copyLayoutRows` (15)
- `copyLayoutRows` (15)
- `copyLayoutRows` (11)

### `filter`
`[native code]` | Self: 0.5% (74.3ms) | Total: 2.4% (326.3ms) | Samples: 68

**Called by:**
- `check` (193)
- `check` (13)
- `toolFindings` (12)
- `visibleToolItems` (8)
- `shapeLiveTurn` (7)
- `shapeTurn` (7)
- `shapedTurn` (6)
- `shapedTurn` (6)
- `toolFindings` (6)
- `shapeTurn` (5)
- `reduceEvent` (4)
- `check` (4)
- `liveClock` (4)
- `shapeTurn` (3)
- `foldSegments` (3)
- `turnViewFrom` (3)
- `toolDiffs` (2)
- `read` (2)
- `harnessIntoStretches` (1)
- `replay` (1)
- `paragraphs` (1)
- `withoutDrafts` (1)
- `shapedTurn` (1)
- `shapeTurn` (1)

**Calls:**
- `(anonymous)` (190)
- `(anonymous)` (8)
- `(anonymous)` (7)
- `(anonymous)` (6)
- `(anonymous)` (5)
- `(anonymous)` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `isEdit` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `isEdit` (1)
- `some` (1)
- `(anonymous)` (1)

### `find`
`[native code]` | Self: 0.4% (56.1ms) | Total: 0.4% (65.6ms) | Samples: 9

**Called by:**
- `lex` (6)
- `shapeTurn` (4)
- `emitNow` (3)
- `shapeTurn` (2)
- `withRetry` (1)
- `carryOpenCalls` (1)
- `gridLength` (1)

**Calls:**
- `(anonymous)` (5)
- `isFinalAnswer` (3)
- `(anonymous)` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:720` | Self: 0.4% (55.1ms) | Total: 0.4% (60.7ms) | Samples: 50

**Called by:**
- `advance` (55)

**Calls:**
- `slice` (5)

### `anonymous`
`[native code]` | Self: 0.4% (55.0ms) | Total: 0.7% (99.4ms) | Samples: 2

**Called by:**
- `internal:readline/emitKeypressEvents` (2)
- `node:readline` (2)
- `internal:readline/interface` (1)
- `internal:repl/node-primordials` (1)
- `require` (1)
- `node:readline` (1)

**Calls:**
- `internal:readline/emitKeypressEvents` (2)
- `internal:readline/interface` (1)
- `internal:primordials` (1)
- `internal:repl/node-primordials` (1)
- `node:events` (1)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4072` | Self: 0.3% (51.6ms) | Total: 0.3% (51.6ms) | Samples: 46

**Called by:**
- `layoutConversation` (46)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4070` | Self: 0.3% (47.1ms) | Total: 0.3% (47.1ms) | Samples: 42

**Called by:**
- `layoutConversation` (42)

### `rowFrameKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2860` | Self: 0.2% (39.2ms) | Total: 0.2% (39.2ms) | Samples: 35

**Called by:**
- `check` (35)

### `some`
`[native code]` | Self: 0.2% (27.2ms) | Total: 0.4% (63.3ms) | Samples: 24

**Called by:**
- `reduceEvent` (12)
- `shapeLiveTurn` (4)
- `repliesIn` (4)
- `startsSession` (3)
- `reduceEvent` (3)
- `turnViewFrom` (3)
- `liveWait` (3)
- `shapeTurn` (2)
- `continuationStart` (2)
- `foldSegments` (2)
- `supersededFooters` (2)
- `livesUnderHeader` (2)
- `withoutHatEnds` (2)
- `keepsRow` (2)
- `shape` (2)
- `foldBackgroundTurns` (1)
- `turnViewFrom` (1)
- `mergeThoughts` (1)
- `liveFoldHidesWork` (1)
- `answerAt` (1)
- `answerAt` (1)
- `filter` (1)
- `liveFoldHidesWork` (1)
- `withoutReadWork` (1)

**Calls:**
- `(anonymous)` (7)
- `(anonymous)` (4)
- `(anonymous)` (4)
- `(anonymous)` (3)
- `(anonymous)` (2)
- `(anonymous)` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `repliesInFold` (1)
- `(anonymous)` (1)
- `hatSaysEnd` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `hatSaysEnd` (1)
- `(anonymous)` (1)
- `shows` (1)
- `(anonymous)` (1)

### `forEach`
`[native code]` | Self: 0.1% (23.2ms) | Total: 98.5% (13.05s) | Samples: 20

**Called by:**
- `runSimulation` (11603)
- `backgroundCall` (27)
- `checkIntegrity` (15)
- `think` (3)
- `say` (1)
- `foldedRun` (1)

**Calls:**
- `(anonymous)` (8891)
- `(anonymous)` (2706)
- `(anonymous)` (10)
- `(anonymous)` (5)
- `(anonymous)` (4)
- `(anonymous)` (3)
- `(anonymous)` (3)
- `(anonymous)` (2)
- `(anonymous)` (2)
- `(anonymous)` (1)
- `record` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:94` | Self: 0.1% (22.7ms) | Total: 0.1% (22.7ms) | Samples: 20

**Called by:**
- `turnArms` (6)
- `turnArms` (3)
- `turnArms` (2)
- `offersShown` (2)
- `turnArms` (2)
- `claudeInPlace` (1)
- `turnViewFrom` (1)
- `foldBackgroundRuns` (1)
- `livesUnderHeader` (1)
- `foldsInOrder` (1)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4071` | Self: 0.1% (21.2ms) | Total: 0.1% (21.2ms) | Samples: 19

**Called by:**
- `layoutConversation` (19)

### `internal:primordials`
`internal:primordials:15` | Self: 0.1% (19.9ms) | Total: 0.1% (19.9ms) | Samples: 1

**Called by:**
- `anonymous` (1)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:54` | Self: 0.1% (19.8ms) | Total: 0.1% (19.8ms) | Samples: 17

**Called by:**
- `nextSeq` (17)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.1% (19.8ms) | Total: 0.1% (19.8ms) | Samples: 14

**Called by:**
- `(anonymous)` (14)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2946` | Self: 0.1% (19.1ms) | Total: 0.2% (35.9ms) | Samples: 17

**Called by:**
- `layoutConversation` (17)
- `layoutConversation` (14)
- `layoutConversation` (1)

**Calls:**
- `statusEdge` (10)
- `statusEdge` (5)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.1% (17.9ms) | Total: 0.1% (17.9ms) | Samples: 16

**Called by:**
- `gridMark` (16)

### `backgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11182` | Self: 0.1% (17.6ms) | Total: 0.3% (47.3ms) | Samples: 16

**Called by:**
- `markBackgroundCall` (43)

**Calls:**
- `forEach` (27)

### `messageRunFoldLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:240` | Self: 0.1% (16.2ms) | Total: 0.1% (16.2ms) | Samples: 15

**Called by:**
- `foldMessageRuns` (15)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:52` | Self: 0.1% (15.4ms) | Total: 0.1% (15.4ms) | Samples: 14

**Called by:**
- `nextSeq` (14)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:748` | Self: 0.1% (14.4ms) | Total: 0.1% (14.4ms) | Samples: 13

**Called by:**
- `(anonymous)` (13)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:799` | Self: 0.1% (14.2ms) | Total: 0.4% (60.7ms) | Samples: 12

**Called by:**
- `map` (54)

**Calls:**
- `copyDataProperties` (42)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:374` | Self: 0.1% (13.9ms) | Total: 0.1% (13.9ms) | Samples: 12

**Called by:**
- `(anonymous)` (12)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1442` | Self: 0.0% (12.3ms) | Total: 0.0% (12.3ms) | Samples: 11

**Called by:**
- `turnViewFrom` (11)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:764` | Self: 0.0% (11.8ms) | Total: 0.0% (11.8ms) | Samples: 11

**Called by:**
- `(anonymous)` (11)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (11.7ms) | Total: 0.0% (11.7ms) | Samples: 11

**Called by:**
- `some` (4)
- `flatIntoArrayWithCallback` (3)
- `findIndex` (1)
- `filter` (1)
- `notedLiveShape` (1)
- `find` (1)

### `statusEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (11.7ms) | Total: 0.0% (11.7ms) | Samples: 10

**Called by:**
- `rowEdge` (10)

### `pageShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18140` | Self: 0.0% (11.5ms) | Total: 0.0% (11.5ms) | Samples: 10

**Called by:**
- `emit` (10)

### `get`
`[native code]` | Self: 0.0% (11.4ms) | Total: 0.0% (11.4ms) | Samples: 10

**Called by:**
- `check` (6)
- `mcpCall` (3)
- `get` (1)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1648` | Self: 0.0% (11.0ms) | Total: 0.1% (15.5ms) | Samples: 10

**Called by:**
- `steadyRows` (14)

**Calls:**
- `sameShape` (4)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3670` | Self: 0.0% (10.8ms) | Total: 2.1% (280.8ms) | Samples: 10

**Called by:**
- `shapedTurn` (254)

**Calls:**
- `liveTurn` (171)
- `shapeTurn` (15)
- `shapeTurn` (9)
- `shapeTurn` (5)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `(anonymous)` (4)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `withRetry` (3)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `(anonymous)` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11183` | Self: 0.0% (10.7ms) | Total: 0.0% (10.7ms) | Samples: 10

**Called by:**
- `forEach` (10)

### `add`
`[native code]` | Self: 0.0% (10.6ms) | Total: 0.0% (10.6ms) | Samples: 8

**Called by:**
- `retainVisibleReplies` (4)
- `check` (2)
- `add` (1)
- `repliesIn` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4350` | Self: 0.0% (10.4ms) | Total: 0.1% (13.5ms) | Samples: 9

**Called by:**
- `advance` (12)

**Calls:**
- `LINE` (3)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:446` | Self: 0.0% (10.2ms) | Total: 0.0% (12.5ms) | Samples: 9

**Called by:**
- `(anonymous)` (11)

**Calls:**
- `wantUnder` (2)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:680` | Self: 0.0% (10.1ms) | Total: 0.0% (11.1ms) | Samples: 9

**Called by:**
- `(anonymous)` (10)

**Calls:**
- `set` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1610` | Self: 0.0% (10.1ms) | Total: 0.0% (10.1ms) | Samples: 9

**Called by:**
- `shapedTurn` (9)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:99` | Self: 0.0% (9.5ms) | Total: 0.0% (9.5ms) | Samples: 9

**Called by:**
- `foldBackgroundRuns` (9)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:95` | Self: 0.0% (9.4ms) | Total: 0.0% (9.4ms) | Samples: 9

**Called by:**
- `turnViewFrom` (7)
- `shapeTurn` (1)
- `shapeTurn` (1)

### `Set`
`[native code]` | Self: 0.0% (9.0ms) | Total: 0.0% (9.0ms) | Samples: 8

**Called by:**
- `retainVisibleReplies` (8)

### `has`
`[native code]` | Self: 0.0% (9.0ms) | Total: 0.0% (9.0ms) | Samples: 8

**Called by:**
- `check` (3)
- `check` (2)
- `set` (1)
- `reduceEvent` (1)
- `unsentTaken` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:819` | Self: 0.0% (8.9ms) | Total: 0.0% (11.2ms) | Samples: 8

**Called by:**
- `(anonymous)` (10)

**Calls:**
- `copyDataProperties` (2)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` | Self: 0.0% (8.8ms) | Total: 0.0% (8.8ms) | Samples: 8

**Called by:**
- `turnViewFrom` (4)
- `withSubagentLines` (4)

### `findIndex`
`[native code]` | Self: 0.0% (8.7ms) | Total: 0.1% (14.6ms) | Samples: 8

**Called by:**
- `reduceEvent` (4)
- `shapeTurn` (4)
- `shapedTurn` (3)
- `lateSteersLast` (1)
- `turnViewFrom` (1)

**Calls:**
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `flatIntoArrayWithCallback`
`[native code]` | Self: 0.0% (8.6ms) | Total: 0.2% (32.7ms) | Samples: 8

**Called by:**
- `flatMap` (7)
- `shownAgentNames` (6)
- `flatIntoArrayWithCallback` (6)
- `shapeTurn` (6)
- `shapeTurn` (2)
- `earlierRun` (1)
- `shapeTurn` (1)

**Calls:**
- `flatIntoArrayWithCallback` (6)
- `(anonymous)` (3)
- `(anonymous)` (3)
- `withoutDrafts` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `withoutDrafts` (1)
- `withoutDrafts` (1)
- `withoutDrafts` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:721` | Self: 0.0% (8.5ms) | Total: 0.0% (8.5ms) | Samples: 7

**Called by:**
- `(anonymous)` (7)

### `agentKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/agentKey.ts:4` | Self: 0.0% (8.2ms) | Total: 0.0% (8.2ms) | Samples: 8

**Called by:**
- `turnFoldStyle` (8)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (8.1ms) | Total: 0.0% (8.1ms) | Samples: 7

**Called by:**
- `forEach` (3)
- `AcpmuxDirectClient` (1)
- `findIndex` (1)
- `filter` (1)
- `some` (1)

### `hasTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:20` | Self: 0.0% (8.0ms) | Total: 0.0% (12.5ms) | Samples: 7

**Called by:**
- `dated` (5)
- `showsTimestamp` (3)
- `showsTimestamp` (2)
- `turnClock` (1)

**Calls:**
- `Date` (4)

### `includes`
`[native code]` | Self: 0.0% (7.9ms) | Total: 0.0% (7.9ms) | Samples: 7

**Called by:**
- `emitNow` (2)
- `list` (2)
- `reduceEvent` (1)
- `emitNow` (1)
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9917` | Self: 0.0% (7.9ms) | Total: 0.0% (8.9ms) | Samples: 7

**Called by:**
- `reduce` (8)

**Calls:**
- `sessionUpdate` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10783` | Self: 0.0% (7.7ms) | Total: 0.0% (8.7ms) | Samples: 7

**Called by:**
- `reduce` (8)

**Calls:**
- `textFromContent` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` | Self: 0.0% (7.7ms) | Total: 0.0% (7.7ms) | Samples: 7

**Called by:**
- `some` (7)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1511` | Self: 0.0% (7.6ms) | Total: 0.1% (18.8ms) | Samples: 7

**Called by:**
- `turnViewFrom` (17)

**Calls:**
- `supersededFooters` (2)
- `supersededFooters` (2)
- `supersededFooters` (2)
- `supersededFooters` (1)
- `sinceAboveWorked` (1)
- `sinceAboveWorked` (1)
- `supersededFooters` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:47` | Self: 0.0% (7.4ms) | Total: 0.0% (7.4ms) | Samples: 6

**Called by:**
- `sorted` (6)

### `WeakRef`
`[native code]` | Self: 0.0% (7.3ms) | Total: 0.0% (7.3ms) | Samples: 7

**Called by:**
- `read` (7)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:690` | Self: 0.0% (7.2ms) | Total: 0.0% (7.2ms) | Samples: 7

**Called by:**
- `(anonymous)` (7)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:804` | Self: 0.0% (7.1ms) | Total: 0.0% (9.4ms) | Samples: 6

**Called by:**
- `(anonymous)` (8)

**Calls:**
- `push` (2)

### `parse`
`[native code]` | Self: 0.0% (6.9ms) | Total: 0.0% (6.9ms) | Samples: 7

**Called by:**
- `parseJSON` (7)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:586` | Self: 0.0% (6.9ms) | Total: 0.0% (6.9ms) | Samples: 6

**Called by:**
- `lex` (6)

### `flatMap`
`[native code]` | Self: 0.0% (6.9ms) | Total: 0.1% (14.1ms) | Samples: 5

**Called by:**
- `outside` (4)
- `shapeTurn` (4)
- `shapeTurn` (3)
- `renderRows` (1)

**Calls:**
- `flatIntoArrayWithCallback` (7)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:623` | Self: 0.0% (6.7ms) | Total: 0.0% (6.7ms) | Samples: 6

**Called by:**
- `settleCompactions` (5)
- `reduceEvent` (1)

### `push`
`[native code]` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `turnViewFrom` (3)
- `check` (2)
- `check` (1)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:10` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `isReply` (2)
- `isBareAgentText` (2)
- `isVisiblyEmptyMessage` (2)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3957` | Self: 0.0% (6.6ms) | Total: 0.0% (6.6ms) | Samples: 6

**Called by:**
- `shapeLiveTurn` (6)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:167` | Self: 0.0% (6.5ms) | Total: 0.1% (13.4ms) | Samples: 6

**Called by:**
- `reduceEvent` (12)

**Calls:**
- `toolDiffs` (2)
- `toolDiffs` (2)
- `toolDiffs` (2)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1631` | Self: 0.0% (6.5ms) | Total: 0.0% (6.5ms) | Samples: 6

**Called by:**
- `sameShape` (4)
- `steadyRows` (2)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (6.5ms) | Total: 0.0% (6.5ms) | Samples: 6

**Called by:**
- `reduceEvent` (4)
- `settleCompactions` (2)

### `every`
`[native code]` | Self: 0.0% (6.5ms) | Total: 0.0% (12.1ms) | Samples: 6

**Called by:**
- `compound` (4)
- `isTakeaway` (4)
- `liveClock` (3)

**Calls:**
- `(anonymous)` (2)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts` | Self: 0.0% (6.5ms) | Total: 0.0% (6.5ms) | Samples: 6

**Called by:**
- `turnViewFrom` (2)
- `turnViewFrom` (2)
- `shapeLiveRows` (1)
- `foldsInOrder` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4413` | Self: 0.0% (6.5ms) | Total: 0.0% (12.1ms) | Samples: 6

**Called by:**
- `advance` (11)

**Calls:**
- `transcriptGap` (2)
- `transcriptGap` (1)
- `transcriptGap` (1)
- `transcriptGap` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:187` | Self: 0.0% (6.5ms) | Total: 0.0% (8.6ms) | Samples: 6

**Called by:**
- `withSubagentLines` (7)
- `turnViewFrom` (1)

**Calls:**
- `deref` (2)

### `seekReplay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (6.4ms) | Total: 0.0% (6.4ms) | Samples: 6

**Called by:**
- `advance` (6)

### `assign`
`[native code]` | Self: 0.0% (6.3ms) | Total: 0.0% (6.3ms) | Samples: 6

**Called by:**
- `codexLiveTurn` (5)
- `codexLiveTurn` (1)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (6.3ms) | Total: 0.0% (6.3ms) | Samples: 6

**Called by:**
- `shapeAs` (6)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2925` | Self: 0.0% (6.2ms) | Total: 0.0% (6.2ms) | Samples: 6

**Called by:**
- `shapedTurn` (6)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:257` | Self: 0.0% (6.2ms) | Total: 0.0% (6.2ms) | Samples: 6

**Called by:**
- `shapedTurn` (5)
- `(anonymous)` (1)

### `cloneObject`
`[native code]` | Self: 0.0% (6.1ms) | Total: 0.0% (6.1ms) | Samples: 6

**Called by:**
- `appendThought` (2)
- `liveFoldHidesWork` (2)
- `shapeTurn` (1)
- `endAssistantSegment` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:517` | Self: 0.0% (5.9ms) | Total: 0.0% (8.3ms) | Samples: 5

**Called by:**
- `simpleCommands` (7)

**Calls:**
- `test` (1)
- `/^\d+$/` (1)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` | Self: 0.0% (5.9ms) | Total: 0.0% (5.9ms) | Samples: 5

**Called by:**
- `shapedTurn` (5)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:517` | Self: 0.0% (5.8ms) | Total: 0.0% (5.8ms) | Samples: 5

**Called by:**
- `turnViewFrom` (5)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4323` | Self: 0.0% (5.8ms) | Total: 0.2% (27.4ms) | Samples: 5

**Called by:**
- `advance` (24)

**Calls:**
- `rowEdge` (17)
- `rowEdge` (1)
- `rowEdge` (1)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1375` | Self: 0.0% (5.7ms) | Total: 0.0% (11.8ms) | Samples: 5

**Called by:**
- `turnViewFrom` (11)

**Calls:**
- `turnFoldStyle` (6)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:165` | Self: 0.0% (5.7ms) | Total: 0.0% (5.7ms) | Samples: 5

**Called by:**
- `(anonymous)` (3)
- `shapedTurn` (2)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:132` | Self: 0.0% (5.6ms) | Total: 0.0% (6.9ms) | Samples: 5

**Called by:**
- `read` (6)

**Calls:**
- `keptPrefix` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10060` | Self: 0.0% (5.6ms) | Total: 0.0% (5.6ms) | Samples: 5

**Called by:**
- `reduce` (5)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11998` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `emit` (5)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (5.5ms) | Total: 0.0% (5.5ms) | Samples: 5

**Called by:**
- `filter` (5)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:549` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `reduceEvent` (4)
- `reduceEvent` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:301` | Self: 0.0% (5.4ms) | Total: 0.6% (83.1ms) | Samples: 5

**Called by:**
- `reduceEvent` (57)
- `reduceEvent` (8)
- `reduceEvent` (4)
- `endAssistantSegment` (3)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `markBackgroundCall` (1)

**Calls:**
- `pullRequestRowKey` (67)
- `pullRequestRowKey` (2)
- `pullRequestRowKey` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1608` | Self: 0.0% (5.4ms) | Total: 0.2% (37.3ms) | Samples: 5

**Called by:**
- `shapedTurn` (34)

**Calls:**
- `sameShape` (14)
- `sameShape` (5)
- `sameShape` (3)
- `sameShape` (3)
- `sameShape` (2)
- `sameShape` (1)
- `sameShape` (1)

### `(unknown)`
`[native code]` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

### `Map`
`[native code]` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `createSimulation` (3)
- `toolDiffs` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `find` (5)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11965` | Self: 0.0% (5.4ms) | Total: 0.0% (5.4ms) | Samples: 5

**Called by:**
- `emit` (5)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4294` | Self: 0.0% (5.4ms) | Total: 0.0% (6.4ms) | Samples: 5

**Called by:**
- `shapeLiveRows` (6)

**Calls:**
- `isButtonFooter` (1)

### `reduceLiveState`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9073` | Self: 0.0% (5.3ms) | Total: 0.0% (5.3ms) | Samples: 5

**Called by:**
- `reduceEvent` (5)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:98` | Self: 0.0% (5.3ms) | Total: 0.0% (5.3ms) | Samples: 5

**Called by:**
- `turnArms` (2)
- `turnArms` (2)
- `umbrellaSteers` (1)

### `clear`
`[native code]` | Self: 0.0% (5.2ms) | Total: 0.0% (5.2ms) | Samples: 5

**Called by:**
- `check` (5)

### `replyFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:316` | Self: 0.0% (5.2ms) | Total: 0.0% (5.2ms) | Samples: 5

**Called by:**
- `pullRequestRowKey` (5)

### `isWorkNarration`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5008` | Self: 0.0% (5.2ms) | Total: 0.0% (5.2ms) | Samples: 5

**Called by:**
- `isTakeaway` (5)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1645` | Self: 0.0% (5.2ms) | Total: 0.0% (5.2ms) | Samples: 5

**Called by:**
- `steadyRows` (5)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:406` | Self: 0.0% (5.1ms) | Total: 0.0% (7.3ms) | Samples: 5

**Called by:**
- `(anonymous)` (7)

**Calls:**
- `textOf` (2)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:551` | Self: 0.0% (5.1ms) | Total: 0.0% (5.1ms) | Samples: 5

**Called by:**
- `reduceEvent` (4)
- `reduceEvent` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1549` | Self: 0.0% (5.0ms) | Total: 0.0% (5.0ms) | Samples: 5

**Called by:**
- `turnViewFrom` (5)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:375` | Self: 0.0% (4.9ms) | Total: 0.0% (7.1ms) | Samples: 2

**Called by:**
- `(anonymous)` (4)

**Calls:**
- `foldOf` (1)
- `foldOf` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12003` | Self: 0.0% (4.9ms) | Total: 0.0% (6.0ms) | Samples: 4

**Called by:**
- `emit` (5)

**Calls:**
- `copyDataProperties` (1)

### `sameIds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:483` | Self: 0.0% (4.8ms) | Total: 0.0% (5.9ms) | Samples: 4

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `isRetryablePrompt` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10505` | Self: 0.0% (4.8ms) | Total: 0.0% (4.8ms) | Samples: 4

**Called by:**
- `reduce` (4)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:42` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `turnViewFrom` (2)
- `sorted` (2)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:69` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `nextSeq` (4)

### `markAgentProgressSource`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:106` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 4

**Called by:**
- `emitNow` (4)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (4.6ms) | Total: 0.0% (4.6ms) | Samples: 2

**Called by:**
- `set` (2)

### `map`
`[native code]` | Self: 0.0% (4.5ms) | Total: 0.5% (74.5ms) | Samples: 4

**Called by:**
- `check` (54)
- `retainVisibleReplies` (5)
- `paragraphs` (3)
- `shapeTurn` (3)
- `textFromContent` (1)
- `toolDiffs` (1)

**Calls:**
- `(anonymous)` (54)
- `(anonymous)` (3)
- `(anonymous)` (3)
- `(anonymous)` (1)
- `(anonymous)` (1)
- `(anonymous)` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:842` | Self: 0.0% (4.5ms) | Total: 5.3% (715.1ms) | Samples: 4

**Called by:**
- `advance` (646)

**Calls:**
- `shapedTurn` (449)
- `shapedTurn` (54)
- `shapedTurn` (19)
- `shapedTurn` (17)
- `shapedTurn` (15)
- `shapedTurn` (14)
- `shapedTurn` (11)
- `shapedTurn` (10)
- `shapedTurn` (7)
- `shapedTurn` (6)
- `shapedTurn` (5)
- `shapedTurn` (5)
- `shapedTurn` (5)
- `shapedTurn` (5)
- `shapedTurn` (4)
- `shapedTurn` (2)
- `shapedTurn` (2)
- `shapedTurn` (2)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)
- `shapedTurn` (1)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2185` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `shapedTurn` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` | Self: 0.0% (4.5ms) | Total: 0.0% (7.5ms) | Samples: 4

**Called by:**
- `filter` (7)

**Calls:**
- `isVisiblyEmptyMessage` (1)
- `hidesEveryCall` (1)
- `isVisiblyEmptyMessage` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:955` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `advance` (4)

### `isQuietThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:28` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `latestRunSteps` (4)

### `Date`
`[native code]` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `hasTimestamp` (4)

### `shapeAs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3942` | Self: 0.0% (4.5ms) | Total: 0.1% (14.9ms) | Samples: 3

**Called by:**
- `shapeLiveRows` (13)

**Calls:**
- `codexRuns` (6)
- `codexRuns` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1011` | Self: 0.0% (4.5ms) | Total: 0.0% (4.5ms) | Samples: 4

**Called by:**
- `advance` (4)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1460` | Self: 0.0% (4.4ms) | Total: 0.0% (11.1ms) | Samples: 4

**Called by:**
- `turnViewFrom` (10)

**Calls:**
- `isVisiblyEmptyMessage` (6)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:377` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `runIn` (4)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:358` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `set` (4)

### `sort`
`[native code]` | Self: 0.0% (4.4ms) | Total: 0.0% (4.4ms) | Samples: 4

**Called by:**
- `liveClock` (3)
- `replay` (1)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1902` | Self: 0.0% (4.4ms) | Total: 0.2% (39.0ms) | Samples: 4

**Called by:**
- `layoutConversation` (36)

**Calls:**
- `rowGridMark` (16)
- `rowGridMark` (4)
- `rowGridMark` (4)
- `rowMark` (3)
- `rowGridMark` (2)
- `rowGridMark` (1)
- `rowGridMark` (1)
- `rowGridMark` (1)

### `gridScale`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:119` | Self: 0.0% (4.3ms) | Total: 0.0% (4.3ms) | Samples: 4

**Called by:**
- `layoutConversation` (4)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4403` | Self: 0.0% (4.2ms) | Total: 0.2% (35.4ms) | Samples: 4

**Called by:**
- `shapeLiveRows` (33)

**Calls:**
- `liveClock` (8)
- `assign` (5)
- `liveClock` (4)
- `liveClock` (3)
- `liveClock` (3)
- `liveClock` (2)
- `liveClock` (2)
- `liveClock` (1)
- `liveClock` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1606` | Self: 0.0% (4.2ms) | Total: 0.0% (4.2ms) | Samples: 4

**Called by:**
- `shapedTurn` (4)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4312` | Self: 0.0% (4.2ms) | Total: 0.0% (6.4ms) | Samples: 4

**Called by:**
- `advance` (6)

**Calls:**
- `visit` (2)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:506` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `turnViewFrom` (4)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2016` | Self: 0.0% (4.1ms) | Total: 0.0% (4.1ms) | Samples: 4

**Called by:**
- `gridMark` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2674` | Self: 0.0% (4.0ms) | Total: 0.0% (4.0ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `isBareAgentText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:22` | Self: 0.0% (3.8ms) | Total: 0.0% (7.2ms) | Samples: 4

**Called by:**
- `isVisiblyEmptyMessage` (7)

**Calls:**
- `isVisiblyEmptyText` (2)
- `isVisiblyEmptyText` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:31` | Self: 0.0% (3.8ms) | Total: 0.0% (3.8ms) | Samples: 3

**Called by:**
- `retainVisibleReplies` (2)
- `answeringPerson` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11945` | Self: 0.0% (3.7ms) | Total: 0.0% (4.7ms) | Samples: 3

**Called by:**
- `emit` (4)

**Calls:**
- `copyDataProperties` (1)

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:650` | Self: 0.0% (3.6ms) | Total: 0.5% (68.4ms) | Samples: 3

**Called by:**
- `advance` (61)

**Calls:**
- `retainVisibleReplies` (14)
- `retainVisibleReplies` (8)
- `retainVisibleReplies` (5)
- `retainVisibleReplies` (5)
- `retainVisibleReplies` (4)
- `retainVisibleReplies` (4)
- `retainVisibleReplies` (4)
- `retainVisibleReplies` (3)
- `retainVisibleReplies` (2)
- `retainVisibleReplies` (2)
- `retainVisibleReplies` (2)
- `retainVisibleReplies` (2)
- `retainVisibleReplies` (2)
- `retainVisibleReplies` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:703` | Self: 0.0% (3.6ms) | Total: 0.0% (4.9ms) | Samples: 3

**Called by:**
- `advance` (4)

**Calls:**
- `firstDateUnchanged` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:305` | Self: 0.0% (3.6ms) | Total: 0.0% (3.6ms) | Samples: 3

**Called by:**
- `reduceEvent` (1)
- `endAssistantSegment` (1)
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:726` | Self: 0.0% (3.6ms) | Total: 0.1% (20.2ms) | Samples: 3

**Called by:**
- `advance` (18)

**Calls:**
- `slice` (15)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:170` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `chatThread`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:8791` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2765` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `notedLiveShape` (3)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4577` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `codexLiveTurn` (3)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:720` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `(anonymous)` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2360` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `shapedTurn` (3)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3945` | Self: 0.0% (3.5ms) | Total: 0.7% (99.7ms) | Samples: 3

**Called by:**
- `shapeLiveTurn` (90)

**Calls:**
- `codexLiveTurn` (33)
- `shapeAs` (13)
- `codexLiveTurn` (11)
- `codexLiveTurn` (6)
- `codexLiveTurn` (5)
- `codexLiveTurn` (5)
- `codexLiveTurn` (3)
- `codexLiveTurn` (3)
- `codexLiveTurn` (2)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)
- `codexLiveTurn` (1)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:32` | Self: 0.0% (3.5ms) | Total: 0.0% (3.5ms) | Samples: 3

**Called by:**
- `sorted` (2)
- `sorted` (1)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:30` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `sorted` (3)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:48` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `sorted` (2)
- `turnViewFrom` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11955` | Self: 0.0% (3.4ms) | Total: 0.0% (5.8ms) | Samples: 3

**Called by:**
- `emit` (5)

**Calls:**
- `copyDataProperties` (2)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1647` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `steadyRows` (3)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4346` | Self: 0.0% (3.4ms) | Total: 0.0% (5.5ms) | Samples: 3

**Called by:**
- `shapeLiveRows` (5)

**Calls:**
- `assign` (1)
- `sendingTo` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9919` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1935` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `gridMark` (3)

### `noticeUnderFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1956` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `gridMark` (3)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:46` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `sorted` (2)
- `turnViewFrom` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10447` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `reduce` (3)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:61` | Self: 0.0% (3.4ms) | Total: 0.1% (15.3ms) | Samples: 3

**Called by:**
- `shapedTurn` (6)
- `retainVisibleReplies` (2)
- `repliesInFold` (1)
- `continuationStart` (1)
- `(anonymous)` (1)
- `answeringPerson` (1)
- `ownSteerIn` (1)
- `shapeTurn` (1)

**Calls:**
- `isBareAgentText` (7)
- `isVisiblyEmptyText` (2)
- `isVisiblyEmptyText` (1)
- `isVisiblyEmptyText` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:207` | Self: 0.0% (3.4ms) | Total: 0.1% (13.5ms) | Samples: 3

**Called by:**
- `withSubagentLines` (7)
- `turnViewFrom` (5)

**Calls:**
- `prefixFlatMap` (6)
- `prefixFlatMap` (2)
- `prefixFlatMap` (1)

### `noteReplace`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `emitNow` (3)

### `isRetryablePrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `retryTargetAt` (2)
- `sameIds` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:563` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `incomingPrompt` (3)

### `MessagePlacement`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `layoutConversation` (3)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:751` | Self: 0.0% (3.4ms) | Total: 0.0% (3.4ms) | Samples: 3

**Called by:**
- `(anonymous)` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:871` | Self: 0.0% (3.3ms) | Total: 0.0% (4.5ms) | Samples: 3

**Called by:**
- `advance` (4)

**Calls:**
- `idleCompactingLine` (1)

### `chunked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:44` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `say` (3)

### `min`
`[native code]` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `sorted` (1)
- `wallSpan` (1)
- `turnViewFrom` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1496` | Self: 0.0% (3.3ms) | Total: 0.0% (4.4ms) | Samples: 3

**Called by:**
- `turnViewFrom` (4)

**Calls:**
- `endedBackgroundTurns` (1)

### `publish`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:22` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `sorted` (3)

### `seekReplay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2242` | Self: 0.0% (3.3ms) | Total: 4.8% (642.5ms) | Samples: 3

**Called by:**
- `advance` (578)

**Calls:**
- `reduce` (567)
- `reduce` (5)
- `reduce` (3)

### `withTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:66` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `nextSeq` (3)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:674` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `(anonymous)` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11984` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `emit` (3)

### `delete`
`[native code]` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `retainVisibleReplies` (2)
- `dropOrdered` (1)

### `firstToken`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/actionTrace.ts:215` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:212` | Self: 0.0% (3.3ms) | Total: 0.0% (12.9ms) | Samples: 3

**Called by:**
- `withSubagentLines` (7)
- `turnViewFrom` (5)

**Calls:**
- `WeakRef` (7)
- `filter` (2)

### `hiddenInBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `noticeOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:66` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `appendLaneNotice` (3)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:201` | Self: 0.0% (3.3ms) | Total: 0.0% (3.3ms) | Samples: 3

**Called by:**
- `cachedToolFindings` (3)

### `cutLongRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:30` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `notedLiveShape` (3)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:810` | Self: 0.0% (3.2ms) | Total: 0.0% (8.4ms) | Samples: 3

**Called by:**
- `(anonymous)` (8)

**Calls:**
- `copyDataProperties` (5)

### `rowMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:230` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `gridMark` (3)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:518` | Self: 0.0% (3.2ms) | Total: 0.0% (5.5ms) | Samples: 3

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `delete` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11951` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `emit` (3)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `seekReplay` (3)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:253` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/layoutCases.ts:131` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 1

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:9` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `isReply` (2)
- `isBareAgentText` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11943` | Self: 0.0% (3.2ms) | Total: 0.0% (4.2ms) | Samples: 3

**Called by:**
- `emit` (4)

**Calls:**
- `copyDataProperties` (1)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1644` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `steadyRows` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2867` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4569` | Self: 0.0% (3.2ms) | Total: 0.0% (6.3ms) | Samples: 3

**Called by:**
- `codexLiveTurn` (4)
- `codexLiveTurn` (2)

**Calls:**
- `every` (3)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shapeLiveRows` (3)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:203` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g`
`[native code]` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `shellCommands` (3)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:738` | Self: 0.0% (3.2ms) | Total: 0.0% (4.4ms) | Samples: 3

**Called by:**
- `(anonymous)` (4)

**Calls:**
- `isLive` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:510` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11861` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `emit` (3)

### `note`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts:19` | Self: 0.0% (3.2ms) | Total: 0.0% (3.2ms) | Samples: 3

**Called by:**
- `set` (3)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:119` | Self: 0.0% (3.2ms) | Total: 0.0% (4.3ms) | Samples: 3

**Called by:**
- `forEach` (4)

**Calls:**
- `openSpans` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:410` | Self: 0.0% (3.1ms) | Total: 0.0% (7.1ms) | Samples: 3

**Called by:**
- `(anonymous)` (7)

**Calls:**
- `filter` (4)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11912` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `emit` (3)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:354` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `(anonymous)` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:774` | Self: 0.0% (3.1ms) | Total: 0.0% (6.6ms) | Samples: 3

**Called by:**
- `advance` (6)

**Calls:**
- `experimentArm` (2)
- `experimentArm` (1)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:129` | Self: 0.0% (3.1ms) | Total: 0.0% (4.2ms) | Samples: 3

**Called by:**
- `pullRequestSourceCommand` (4)

**Calls:**
- `/"(?:[^"\\]\|\\.)*"\|'[^']*'/g` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12004` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `emit` (3)

### `settleCompactions`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11444` | Self: 0.0% (3.1ms) | Total: 0.0% (13.2ms) | Samples: 3

**Called by:**
- `reduceEvent` (7)
- `reduceEvent` (5)

**Calls:**
- `compactionRows` (5)
- `compactionRows` (2)
- `compactionRows` (1)
- `compactionRows` (1)

### `isArray`
`[native code]` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `recordedPromptParts` (2)
- `namedIn` (1)

### `LINE`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `layoutConversation` (3)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4307` | Self: 0.0% (3.1ms) | Total: 0.4% (57.9ms) | Samples: 3

**Called by:**
- `advance` (53)

**Calls:**
- `gridMark` (36)
- `gridMark` (5)
- `gridMark` (4)
- `gridMark` (3)
- `gridMark` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12020` | Self: 0.0% (3.1ms) | Total: 0.0% (5.4ms) | Samples: 3

**Called by:**
- `emit` (5)

**Calls:**
- `copyDataProperties` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:38` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `member` (3)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:275` | Self: 0.0% (3.1ms) | Total: 0.0% (3.1ms) | Samples: 3

**Called by:**
- `reduceEvent` (3)

### `split`
`[native code]` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `isPullRequestCommand` (2)
- `paragraphs` (1)

### `out`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2565` | Self: 0.0% (3.0ms) | Total: 0.0% (6.1ms) | Samples: 3

**Called by:**
- `(anonymous)` (5)
- `(anonymous)` (1)

**Calls:**
- `staysOut` (2)
- `staysOut` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:176` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `turnViewFrom` (3)

### `isLineRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2866` | Self: 0.0% (3.0ms) | Total: 0.0% (4.1ms) | Samples: 3

**Called by:**
- `isReceivedLine` (3)
- `isStepRow` (1)

**Calls:**
- `isIncomingRunLine` (1)

### `readCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:52` | Self: 0.0% (3.0ms) | Total: 0.0% (5.2ms) | Samples: 3

**Called by:**
- `renderCall` (5)

**Calls:**
- `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i` (2)

### `startsWith`
`[native code]` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `bgDoneNotice` (2)
- `promptOf` (1)

### `isVisiblyEmptyMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `answeringPerson` (1)
- `ownSteerIn` (1)
- `(anonymous)` (1)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:469` | Self: 0.0% (3.0ms) | Total: 0.0% (3.0ms) | Samples: 3

**Called by:**
- `set` (3)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4056` | Self: 0.0% (2.9ms) | Total: 0.0% (5.3ms) | Samples: 3

**Called by:**
- `shapeTurn` (5)

**Calls:**
- `turnFoldStyle` (1)
- `turnFoldStyle` (1)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:414` | Self: 0.0% (2.9ms) | Total: 0.0% (2.9ms) | Samples: 3

**Called by:**
- `rowFindings` (3)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:144` | Self: 0.0% (2.9ms) | Total: 0.0% (5.7ms) | Samples: 3

**Called by:**
- `(anonymous)` (6)

**Calls:**
- `split` (2)
- `/\s+/` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` | Self: 0.0% (2.8ms) | Total: 0.0% (2.8ms) | Samples: 3

**Called by:**
- `map` (3)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:29` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `sorted` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2543` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:331` | Self: 0.0% (2.5ms) | Total: 9.7% (1.28s) | Samples: 2

**Called by:**
- `(anonymous)` (1158)

**Calls:**
- `turnViewFrom` (646)
- `turnViewFrom` (125)
- `turnViewFrom` (61)
- `turnViewFrom` (55)
- `turnViewFrom` (38)
- `turnViewFrom` (32)
- `turnViewFrom` (25)
- `turnViewFrom` (21)
- `turnViewFrom` (20)
- `turnViewFrom` (18)
- `turnViewFrom` (9)
- `turnViewFrom` (9)
- `turnViewFrom` (6)
- `turnViewFrom` (6)
- `turnViewFrom` (6)
- `turnViewFrom` (6)
- `turnViewFrom` (5)
- `turnViewFrom` (5)
- `turnViewFrom` (5)
- `turnViewFrom` (5)
- `turnViewFrom` (4)
- `turnViewFrom` (4)
- `turnViewFrom` (4)
- `turnViewFrom` (4)
- `turnViewFrom` (3)
- `turnViewFrom` (3)
- `turnViewFrom` (2)
- `turnViewFrom` (2)
- `turnViewFrom` (2)
- `turnViewFrom` (2)
- `turnViewFrom` (2)
- `turnViewFrom` (2)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)
- `turnViewFrom` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:487` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `answeredInChat`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `cutLongRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:426` | Self: 0.0% (2.5ms) | Total: 0.0% (2.5ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1389` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `retryTargetAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:351` | Self: 0.0% (2.4ms) | Total: 0.0% (5.8ms) | Samples: 2

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `isRetryablePrompt` (2)
- `isRetryablePrompt` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3343` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `steeredAsk`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2039` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11717` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:656` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `isReply` (1)
- `isVisiblyEmptyMessage` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11954` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `emit` (2)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `liveTurn` (2)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:623` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `isPullRequestCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:169` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:140` | Self: 0.0% (2.4ms) | Total: 0.0% (4.6ms) | Samples: 2

**Called by:**
- `shapeTurn` (4)

**Calls:**
- `spanTimes` (2)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9893` | Self: 0.0% (2.4ms) | Total: 4.7% (630.1ms) | Samples: 2

**Called by:**
- `seekReplay` (567)

**Calls:**
- `reduceEvent` (120)
- `reduceEvent` (76)
- `reduceEvent` (67)
- `reduceEvent` (24)
- `reduceEvent` (17)
- `reduceEvent` (17)
- `reduceEvent` (15)
- `reduceEvent` (12)
- `reduceEvent` (11)
- `reduceEvent` (9)
- `reduceEvent` (8)
- `reduceEvent` (8)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (7)
- `reduceEvent` (5)
- `reduceEvent` (5)
- `reduceEvent` (5)
- `reduceEvent` (5)
- `reduceEvent` (5)
- `reduceEvent` (5)
- `reduceEvent` (5)
- `reduceEvent` (4)
- `reduceEvent` (4)
- `reduceEvent` (4)
- `reduceEvent` (4)
- `reduceEvent` (4)
- `reduceEvent` (4)
- `reduceEvent` (3)
- `reduceEvent` (3)
- `reduceEvent` (3)
- `reduceEvent` (3)
- `reduceEvent` (3)
- `reduceEvent` (3)
- `reduceEvent` (3)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (2)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)

### `checkIntegrity`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:73` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `check` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11977` | Self: 0.0% (2.4ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `emit` (3)

**Calls:**
- `includes` (1)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4827` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `liveFoldHidesWork` (2)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1619` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1544` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:689` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `advance` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4328` | Self: 0.0% (2.4ms) | Total: 0.0% (3.5ms) | Samples: 2

**Called by:**
- `advance` (3)

**Calls:**
- `heightAt` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11908` | Self: 0.0% (2.4ms) | Total: 0.0% (5.8ms) | Samples: 2

**Called by:**
- `emit` (5)

**Calls:**
- `noteReplace` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:952` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `advance` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:998` | Self: 0.0% (2.4ms) | Total: 0.0% (3.5ms) | Samples: 2

**Called by:**
- `advance` (3)

**Calls:**
- `copyDataProperties` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:287` | Self: 0.0% (2.4ms) | Total: 0.0% (2.4ms) | Samples: 2

**Called by:**
- `forEach` (2)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:20` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `shellCommands` (2)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:169` | Self: 0.0% (2.3ms) | Total: 0.1% (14.3ms) | Samples: 2

**Called by:**
- `(anonymous)` (13)

**Calls:**
- `experimentArm` (9)
- `experimentArm` (1)
- `experimentArm` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11696` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `foldOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `check` (1)
- `check` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:519` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:530` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `lex` (2)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:208` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:428` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12006` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `emit` (2)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:323` | Self: 0.0% (2.3ms) | Total: 8.5% (1.13s) | Samples: 2

**Called by:**
- `(anonymous)` (1011)

**Calls:**
- `seekReplay` (578)
- `seekReplay` (425)
- `seekReplay` (6)

### `noticeOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `appendLaneNotice` (2)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:462` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `set` (2)

### `entries`
`[native code]` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `performIteration` (1)
- `check` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3935` | Self: 0.0% (2.3ms) | Total: 0.1% (13.9ms) | Samples: 2

**Called by:**
- `shapeLiveTurn` (13)

**Calls:**
- `turnClock` (7)
- `turnClock` (3)
- `turnClock` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:634` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `advance` (2)

### `nativeBefore`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:17297` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12021` | Self: 0.0% (2.3ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `emit` (3)

**Calls:**
- `promptCountAwaited` (1)

### `wantUnder`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `check` (2)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:508` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11981` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `emit` (2)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:375` | Self: 0.0% (2.3ms) | Total: 0.2% (31.4ms) | Samples: 2

**Called by:**
- `runIn` (28)

**Calls:**
- `lex` (10)
- `lex` (7)
- `lex` (6)
- `lex` (1)
- `lex` (1)
- `lex` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10890` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `isWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1786` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `repliesIn` (2)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (2.3ms) | Total: 0.0% (2.3ms) | Samples: 2

**Called by:**
- `layoutConversation` (2)

### `prevDrawnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2889` | Self: 0.0% (2.3ms) | Total: 0.0% (3.3ms) | Samples: 2

**Called by:**
- `layoutConversation` (3)

**Calls:**
- `hidesEveryCall` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:54` | Self: 0.0% (2.2ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `map` (3)

**Calls:**
- `replace` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:373` | Self: 0.0% (2.2ms) | Total: 0.0% (5.3ms) | Samples: 2

**Called by:**
- `(anonymous)` (5)

**Calls:**
- `isLive` (2)
- `isLive` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:601` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `get`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `member` (1)
- `shapedTurn` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3948` | Self: 0.0% (2.2ms) | Total: 0.0% (11.5ms) | Samples: 2

**Called by:**
- `shapeLiveTurn` (10)

**Calls:**
- `livesUnderHeader` (3)
- `livesUnderHeader` (2)
- `livesUnderHeader` (2)
- `livesUnderHeader` (1)

### `performIteration`
`[native code]` | Self: 0.0% (2.2ms) | Total: 0.0% (3.4ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)
- `turnChangedFiles` (1)

**Calls:**
- `entries` (1)

### `withRetry`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3716` | Self: 0.0% (2.2ms) | Total: 0.0% (3.2ms) | Samples: 2

**Called by:**
- `notedLiveShape` (3)

**Calls:**
- `find` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11930` | Self: 0.0% (2.2ms) | Total: 0.0% (3.2ms) | Samples: 2

**Called by:**
- `emit` (3)

**Calls:**
- `sessionEntryList` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4430` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `advance` (2)

### `test`
`[native code]` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `noticeBody` (1)
- `lex` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10016` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `isEditCard`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `rowGridMark` (2)

### `reduceLiveState`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11891` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `emit` (2)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3480` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `keys`
`[native code]` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `citeBackground` (1)
- `answeredInChat` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:363` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `set` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11753` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11946` | Self: 0.0% (2.2ms) | Total: 0.0% (5.5ms) | Samples: 2

**Called by:**
- `emit` (5)

**Calls:**
- `copyDataProperties` (3)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `set` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:791` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `advance` (2)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:527` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:767` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `/(?:^\|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i`
`[native code]` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `readCall` (2)

### `hasMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:6` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `visit` (2)

### `noteNotRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:127` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `reduceRun` (2)

### `textOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:230` | Self: 0.0% (2.2ms) | Total: 0.0% (2.2ms) | Samples: 2

**Called by:**
- `check` (2)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:503` | Self: 0.0% (2.2ms) | Total: 0.0% (9.0ms) | Samples: 2

**Called by:**
- `turnViewFrom` (8)

**Calls:**
- `slice` (6)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:320` | Self: 0.0% (2.2ms) | Total: 0.0% (8.8ms) | Samples: 2

**Called by:**
- `reduceEvent` (4)
- `reduceEvent` (2)
- `reduceEvent` (2)

**Calls:**
- `noteChange` (3)
- `noteChange` (2)
- `noteChange` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:867` | Self: 0.0% (2.1ms) | Total: 0.0% (5.5ms) | Samples: 2

**Called by:**
- `advance` (5)

**Calls:**
- `hiddenInBackground` (3)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:839` | Self: 0.0% (2.1ms) | Total: 0.0% (6.8ms) | Samples: 2

**Called by:**
- `advance` (6)

**Calls:**
- `showsTimestamp` (2)
- `showsTimestamp` (2)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1903` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `layoutConversation` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:289` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1564` | Self: 0.0% (2.1ms) | Total: 0.4% (59.6ms) | Samples: 2

**Called by:**
- `turnViewFrom` (54)

**Calls:**
- `steadyRows` (34)
- `steadyRows` (9)
- `steadyRows` (4)
- `steadyRows` (2)
- `steadyRows` (2)
- `steadyRows` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:258` | Self: 0.0% (2.1ms) | Total: 0.1% (18.4ms) | Samples: 2

**Called by:**
- `(anonymous)` (10)
- `shapedTurn` (7)

**Calls:**
- `messageRunFoldLook` (15)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:714` | Self: 0.0% (2.1ms) | Total: 0.0% (3.3ms) | Samples: 2

**Called by:**
- `(anonymous)` (3)

**Calls:**
- `/^(turn_end\|turn_result\|status ready)$/` (1)

### `subsessionCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:71` | Self: 0.0% (2.1ms) | Total: 0.1% (15.0ms) | Samples: 2

**Called by:**
- `startOf` (14)

**Calls:**
- `mcpCall` (8)
- `mcpCall` (3)
- `mcpCall` (1)

### `opensTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `check` (2)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4990` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `answerAt` (1)
- `repliesIn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11995` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `emit` (2)

### `wallSpan`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:166` | Self: 0.0% (2.1ms) | Total: 0.0% (3.1ms) | Samples: 2

**Called by:**
- `turnClock` (3)

**Calls:**
- `spanTimes` (1)

### `followWindow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:70` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `currentLanguage` (2)

### `spanTimes`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:82` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `turnWork` (2)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:177` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `turnViewFrom` (1)
- `withSubagentLines` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `memberOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:171` | Self: 0.0% (2.1ms) | Total: 0.0% (3.3ms) | Samples: 2

**Called by:**
- `foldBackgroundRuns` (3)

**Calls:**
- `memberKind` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:499` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `lastWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts:153` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4831` | Self: 0.0% (2.1ms) | Total: 0.0% (3.3ms) | Samples: 2

**Called by:**
- `liveFoldHidesWork` (3)

**Calls:**
- `flatIntoArrayWithCallback` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10970` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3350` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4429` | Self: 0.0% (2.1ms) | Total: 0.0% (3.3ms) | Samples: 2

**Called by:**
- `advance` (3)

**Calls:**
- `tailGap` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10995` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:42` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2310` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `landSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11424` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (1)
- `reduceEvent` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1457` | Self: 0.0% (2.1ms) | Total: 0.0% (5.3ms) | Samples: 2

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `lateSteersLast` (3)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1105` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:292` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (1)
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:769` | Self: 0.0% (2.1ms) | Total: 0.2% (34.5ms) | Samples: 2

**Called by:**
- `advance` (32)

**Calls:**
- `turnArms` (11)
- `turnArms` (6)
- `turnArms` (6)
- `turnArms` (4)
- `turnArms` (3)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:371` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `layoutConversation` (2)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:384` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:299` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `stopRunning`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:827` | Self: 0.0% (2.1ms) | Total: 0.0% (4.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (4)

**Calls:**
- `values` (2)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:530` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1349` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (2)

### `deref`
`[native code]` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `read` (2)

### `end`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:380` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `simpleCommands` (2)

### `base`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:133` | Self: 0.0% (2.1ms) | Total: 0.0% (2.1ms) | Samples: 2

**Called by:**
- `unwrap` (2)

### `replace`
`[native code]` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `(anonymous)` (1)
- `shellCommands` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3544` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `some` (2)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:352` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `set` (2)

### `carryOpenCalls`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9577` | Self: 0.0% (2.0ms) | Total: 0.0% (3.1ms) | Samples: 2

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `find` (1)

### `withSubagentLines`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:449` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `advance` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` | Self: 0.0% (2.0ms) | Total: 0.0% (4.1ms) | Samples: 2

**Called by:**
- `notedLiveShape` (4)

**Calls:**
- `liveTurn` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9965` | Self: 0.0% (2.0ms) | Total: 0.6% (83.6ms) | Samples: 2

**Called by:**
- `reduce` (76)

**Calls:**
- `reduce` (57)
- `reduce` (5)
- `reduce` (3)
- `reduce` (3)
- `reduce` (2)
- `reduce` (1)
- `reduce` (1)
- `reduce` (1)
- `reduce` (1)

### `lateSteersLast`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1823` | Self: 0.0% (2.0ms) | Total: 0.0% (3.1ms) | Samples: 2

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `findIndex` (1)

### `turnCopyParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts:27` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `shapeTurn` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10682` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduce` (2)

### `clearTimeout`
`[native code]` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `emitNow` (2)

### `continuationStart`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `turnClock` (2)

### `hidesEveryCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:30` | Self: 0.0% (2.0ms) | Total: 0.0% (12.1ms) | Samples: 2

**Called by:**
- `drawsNothing` (5)
- `shows` (3)
- `prevDrawnRow` (1)
- `layoutConversation` (1)
- `(anonymous)` (1)

**Calls:**
- `visibleToolItems` (8)
- `visibleToolItems` (1)

### `unwrap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:231` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `runIn` (2)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:252` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:559` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `rowFindings` (2)

### `Symbol`
`[native code]` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `delete` (2)

### `liveShellLabel`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4726` | Self: 0.0% (2.0ms) | Total: 0.0% (5.4ms) | Samples: 2

**Called by:**
- `codexLiveTurn` (4)
- `liveWait` (1)

**Calls:**
- `currentLanguage` (2)
- `currentLanguage` (1)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:192` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11899` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `emit` (2)

### `isStepRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `rowGridMark` (2)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4548` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `codexLiveTurn` (2)

### `emit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11609` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `seekReplay` (2)

### `withoutDrafts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3580` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `flatIntoArrayWithCallback` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2270` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4624` | Self: 0.0% (2.0ms) | Total: 0.0% (5.1ms) | Samples: 2

**Called by:**
- `codexLiveTurn` (5)

**Calls:**
- `some` (3)

### `settingArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `experimentArm` (2)

### `isTurnPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `advance` (2)

### `chunked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:47` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `say` (1)
- `think` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1620` | Self: 0.0% (2.0ms) | Total: 0.0% (2.0ms) | Samples: 2

**Called by:**
- `shapedTurn` (2)

### `awaitsPermission`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `(anonymous)` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2551` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `some` (2)

### `read`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:186` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `turnViewFrom` (1)
- `withSubagentLines` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:948` | Self: 0.0% (1.9ms) | Total: 0.0% (5.2ms) | Samples: 2

**Called by:**
- `advance` (5)

**Calls:**
- `some` (3)

### `values`
`[native code]` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `stopRunning` (2)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `turnViewFrom` (2)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:374` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `rowFindings` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4209` | Self: 0.0% (1.9ms) | Total: 0.1% (23.6ms) | Samples: 2

**Called by:**
- `advance` (22)

**Calls:**
- `rowEdge` (14)
- `nextDrawnRow` (4)
- `prevDrawnRow` (1)
- `rowEdge` (1)

### `markOneRowChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts:31` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `sorted` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:831` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `advance` (2)

### `staysOut`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.9ms) | Total: 0.0% (1.9ms) | Samples: 2

**Called by:**
- `out` (2)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4194` | Self: 0.0% (1.9ms) | Total: 0.0% (8.0ms) | Samples: 2

**Called by:**
- `shapeLiveRows` (7)
- `shapeTurn` (1)

**Calls:**
- `continuationStart` (2)
- `continuationStart` (2)
- `continuationStart` (2)

### `isStatusKind`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2763` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `isStatusRow` (1)
- `statusEdge` (1)

### `carryOpenCalls`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9576` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `reduceEvent` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10279` | Self: 0.0% (1.8ms) | Total: 0.0% (3.0ms) | Samples: 2

**Called by:**
- `reduce` (3)

**Calls:**
- `promptEndsBackground` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2919` | Self: 0.0% (1.8ms) | Total: 0.0% (2.8ms) | Samples: 2

**Called by:**
- `notedLiveShape` (2)
- `shapedTurn` (1)

**Calls:**
- `cloneObject` (1)

### `isWorkedLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2014` | Self: 0.0% (1.8ms) | Total: 0.0% (1.8ms) | Samples: 2

**Called by:**
- `isStepRow` (1)
- `topsIncomingTurn` (1)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:56` | Self: 0.0% (1.4ms) | Total: 0.0% (1.4ms) | Samples: 1

**Called by:**
- `nextSeq` (1)

### `liveLineFrame`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:123` | Self: 0.0% (1.4ms) | Total: 0.0% (1.4ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:425` | Self: 0.0% (1.4ms) | Total: 0.0% (1.4ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:105` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4922` | Self: 0.0% (1.3ms) | Total: 0.0% (2.5ms) | Samples: 1

**Called by:**
- `liveFoldHidesWork` (2)

**Calls:**
- `steps` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:429` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `withoutDrafts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3584` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11151` | Self: 0.0% (1.3ms) | Total: 0.9% (129.6ms) | Samples: 1

**Called by:**
- `reduceEvent` (117)

**Calls:**
- `backgroundCall` (72)
- `backgroundCall` (43)
- `backgroundCall` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2719` | Self: 0.0% (1.3ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (1)

### `backgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `markBackgroundCall` (1)

### `exec`
`[native code]` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `laneNotice` (1)

### `startedTasks`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:22` | Self: 0.0% (1.3ms) | Total: 0.1% (18.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (17)

**Calls:**
- `startOf` (16)

### `drawsNothing`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:181` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `turnWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:137` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `liveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3604` | Self: 0.0% (1.3ms) | Total: 1.4% (191.8ms) | Samples: 1

**Called by:**
- `notedLiveShape` (171)
- `(anonymous)` (2)

**Calls:**
- `shapeLiveTurn` (153)
- `shapeLiveTurn` (7)
- `shapeLiveTurn` (4)
- `shapeLiveTurn` (4)
- `shapeLiveTurn` (2)
- `shapeLiveTurn` (2)

### `isLineRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2863` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `isReceivedLine` (1)

### `rowAirLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:37` | Self: 0.0% (1.3ms) | Total: 0.0% (1.3ms) | Samples: 1

**Called by:**
- `transcriptLineRow` (1)

### `noticeBody`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:217` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `provenanceNotice` (1)

### `noteChange`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:468` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `set` (1)

### `/(?<!\S)(?:--body(?:-file)?\|--title\|-b\|-t)(?:=\|\s+)((?:\\[\s\S]\|"(?:[^"\\]\|\\.)*"\|'[^']*'\|[^\s\\;&\|()"'])+)/g`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `callText` (1)

### `liveGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:75` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `liveStepGap` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:347` | Self: 0.0% (1.2ms) | Total: 4.1% (547.3ms) | Samples: 1

**Called by:**
- `(anonymous)` (488)

**Calls:**
- `layoutConversation` (315)
- `layoutConversation` (53)
- `layoutConversation` (24)
- `layoutConversation` (22)
- `layoutConversation` (12)
- `layoutConversation` (11)
- `layoutConversation` (6)
- `layoutConversation` (5)
- `layoutConversation` (4)
- `layoutConversation` (3)
- `layoutConversation` (3)
- `layoutConversation` (3)
- `layoutConversation` (3)
- `layoutConversation` (2)
- `layoutConversation` (2)
- `layoutConversation` (2)
- `layoutConversation` (2)
- `layoutConversation` (2)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)
- `layoutConversation` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3917` | Self: 0.0% (1.2ms) | Total: 0.0% (4.4ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (4)

**Calls:**
- `lineCall` (2)
- `lineCall` (1)

### `markRecovered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:917` | Self: 0.0% (1.2ms) | Total: 0.0% (11.5ms) | Samples: 1

**Called by:**
- `emitNow` (10)

**Calls:**
- `markOneRowChange` (3)
- `markOneRowChange` (2)
- `markOneRowChange` (2)
- `markOneRowChange` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:676` | Self: 0.0% (1.2ms) | Total: 0.2% (27.2ms) | Samples: 1

**Called by:**
- `advance` (25)

**Calls:**
- `read` (5)
- `read` (5)
- `read` (4)
- `read` (3)
- `read` (2)
- `read` (2)
- `read` (1)
- `read` (1)
- `read` (1)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1357` | Self: 0.0% (1.2ms) | Total: 0.0% (4.5ms) | Samples: 1

**Called by:**
- `shapedTurn` (4)

**Calls:**
- `isVisiblyEmptyMessage` (1)
- `isVisiblyEmptyMessage` (1)
- `isVisiblyEmptyMessage` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4351` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:116` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnEnd` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:542` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `freshLayoutArrays` (1)

### `ownSteerIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `steeredLiveTurn` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1554` | Self: 0.0% (1.2ms) | Total: 0.0% (5.6ms) | Samples: 1

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `cutLongRuns` (2)
- `afterSends` (1)
- `cutLongRuns` (1)

### `answerAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1806` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `foldSegments` (1)

### `foregroundAgents`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4606` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4432` | Self: 0.0% (1.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `advance` (2)

**Calls:**
- `copyDataProperties` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `some` (1)

### `sameMembers`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `foldMessageRuns` (1)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:127` | Self: 0.0% (1.2ms) | Total: 0.0% (2.5ms) | Samples: 1

**Called by:**
- `pullRequestSourceCommand` (2)

**Calls:**
- `/(?<!\S)(?:--body(?:-file)?\|--title\|-b\|-t)(?:=\|\s+)((?:\\[\s\S]\|"(?:[^"\\]\|\\.)*"\|'[^']*'\|[^\s\\;&\|()"'])+)/g` (1)

### `bareWorked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4441` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `shownAgentNames`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1996` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `foldBackgroundTurns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts:180` | Self: 0.0% (1.2ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `some` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4252` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `steeredAsk`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2038` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `followWindow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `currentLanguage` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2494` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `liveShellLabel`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `liveWait` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4578` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `keptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:87` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `prefixFlatMap` (1)

### `readMcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:66` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `mcpCall` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:400` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `runIn` (1)

### `compactedSteer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `summarize`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(module)` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:387` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `runIn` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:331` | Self: 0.0% (1.2ms) | Total: 0.1% (14.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (4)
- `reduceEvent` (3)
- `reduceEvent` (2)
- `reduceEvent` (1)
- `reduceEvent` (1)
- `reduceEvent` (1)

**Calls:**
- `keepOrdered` (4)
- `keepOrdered` (2)
- `keepOrdered` (2)
- `keepOrdered` (1)
- `keepOrdered` (1)
- `keepOrdered` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:518` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `simpleCommands` (1)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `steadyRows` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4337` | Self: 0.0% (1.2ms) | Total: 0.0% (5.4ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (5)

**Calls:**
- `liveShellLabel` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2549` | Self: 0.0% (1.2ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)
- `notedLiveShape` (1)

**Calls:**
- `some` (2)

### `turnChangedFiles`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:368` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11924` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emit` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12035` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emit` (1)

### `checkIntegrity`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `check` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1409` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `hatSaysEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `some` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11940` | Self: 0.0% (1.2ms) | Total: 0.0% (3.7ms) | Samples: 1

**Called by:**
- `emit` (3)

**Calls:**
- `copyDataProperties` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1547` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `hatSaysEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:144` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `some` (1)

### `firstVisible`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/scrollAnchor.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `preserveScrollAnchorTop` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4315` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:857` | Self: 0.0% (1.2ms) | Total: 0.0% (3.6ms) | Samples: 1

**Called by:**
- `(module)` (3)

**Calls:**
- `say` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4191` | Self: 0.0% (1.2ms) | Total: 0.0% (5.6ms) | Samples: 1

**Called by:**
- `advance` (5)

**Calls:**
- `gridScale` (4)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:693` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4322` | Self: 0.0% (1.2ms) | Total: 0.0% (3.4ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (3)

**Calls:**
- `liveClock` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11031` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `withoutDrafts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3581` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `exitCode`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `mergeToolItem` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:267` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:495` | Self: 0.0% (1.2ms) | Total: 0.0% (4.5ms) | Samples: 1

**Called by:**
- `reduce` (4)

**Calls:**
- `noteNotRun` (2)
- `noteNotRun` (1)

### `withSubagentLines`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:443` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11708` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `isWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `repliesIn` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:841` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:82` | Self: 0.0% (1.2ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `forEach` (2)

**Calls:**
- `isReply` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11023` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `steadyRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1595` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4330` | Self: 0.0% (1.2ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (2)

**Calls:**
- `liveCompaction` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:526` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3848` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `repliesIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2066` | Self: 0.0% (1.2ms) | Total: 0.0% (5.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (5)

**Calls:**
- `isTakeaway` (2)
- `isTakeaway` (1)
- `isTakeaway` (1)

### `isEdit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `filter` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:668` | Self: 0.0% (1.2ms) | Total: 1.6% (217.9ms) | Samples: 1

**Called by:**
- `(anonymous)` (194)

**Calls:**
- `filter` (193)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:805` | Self: 0.0% (1.2ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `(anonymous)` (2)

**Calls:**
- `push` (1)

### `trimmed`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:1085` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `promptOf` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:386` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `runIn` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:441` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4246` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1406` | Self: 0.0% (1.2ms) | Total: 0.0% (8.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (7)

**Calls:**
- `filter` (6)

### `keepsReplyRoom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2738` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `rowEdge` (1)

### `headsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1938` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `gridMark` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10667` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4414` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `receivedAgentMessages`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4844` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4172` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `findIndex` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:909` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1461` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2767` | Self: 0.0% (1.2ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (3)

**Calls:**
- `out` (1)
- `out` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10721` | Self: 0.0% (1.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `turnTotals` (1)

### `views`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `publishedSubagentViews` (1)

### `foldsAsWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `at`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12002` | Self: 0.0% (1.2ms) | Total: 0.0% (4.4ms) | Samples: 1

**Called by:**
- `emit` (4)

**Calls:**
- `shownQueue` (3)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:736` | Self: 0.0% (1.2ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (2)

**Calls:**
- `drawnAt` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4324` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `isReceivedLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2148` | Self: 0.0% (1.2ms) | Total: 0.0% (6.6ms) | Samples: 1

**Called by:**
- `isAgentPrompt` (6)

**Calls:**
- `isLineRow` (3)
- `isLineRow` (1)
- `isLineRow` (1)

### `drawnTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3650` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:434` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:403` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `rowFindings` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:254` | Self: 0.0% (1.2ms) | Total: 0.0% (5.3ms) | Samples: 1

**Called by:**
- `reduceEvent` (5)

**Calls:**
- `startsSession` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11119` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `sinceAboveWorked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1659` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `ownerRecord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:318` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `promptOf` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `some` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4195` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `advance` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1505` | Self: 0.0% (1.2ms) | Total: 0.1% (20.6ms) | Samples: 1

**Called by:**
- `turnViewFrom` (19)

**Calls:**
- `foldMessageRuns` (7)
- `foldMessageRuns` (5)
- `foldMessageRuns` (2)
- `foldMessageRuns` (1)
- `foldMessageRuns` (1)
- `foldMessageRuns` (1)
- `foldMessageRuns` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:986` | Self: 0.0% (1.2ms) | Total: 0.0% (5.9ms) | Samples: 1

**Called by:**
- `advance` (5)

**Calls:**
- `noteKeptPrefix` (2)
- `noteKeptPrefix` (1)
- `noteKeptPrefix` (1)

### `promptRoot`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:18130` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:746` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `isVisiblyEmptyText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts:8` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `isVisiblyEmptyMessage` (1)

### `splice`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `dropOrdered` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2496` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `recordedPromptParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/inlinePrompt.ts:181` | Self: 0.0% (1.2ms) | Total: 0.0% (3.4ms) | Samples: 1

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `isArray` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1566` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `isSendRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:226` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `check` (1)

### `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i`
`[native code]` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `offerResult`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:58` | Self: 0.0% (1.2ms) | Total: 0.0% (1.2ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2282` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `footerWorkingGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:308` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `transcriptGap` (1)

### `readMember`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:71` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `member` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4438` | Self: 0.0% (1.1ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `advance` (1)
- `check` (1)

**Calls:**
- `finish` (1)

### `answeringPerson`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1361` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10488` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2402` | Self: 0.0% (1.1ms) | Total: 0.0% (6.3ms) | Samples: 1

**Called by:**
- `notedLiveShape` (4)
- `shapedTurn` (2)

**Calls:**
- `filter` (5)

### `views`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:916` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `publishedSubagentViews` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:833` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3914` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:311` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `memberKind`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:94` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `memberOf` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:348` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `offerResult`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:59` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:502` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (2)

**Calls:**
- `max` (1)

### `/^\d+$/`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `lex` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11997` | Self: 0.0% (1.1ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `emit` (3)

**Calls:**
- `copyDataProperties` (2)

### `finish`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:45` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `cachedToolFindings` (1)

### `openSpans`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:43` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `earlierRun` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:728` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:32` | Self: 0.0% (1.1ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `mergeToolItem` (2)

**Calls:**
- `map` (1)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `read` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4275` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `lineOriginOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:125` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `promptOf` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10486` | Self: 0.0% (1.1ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `copyDataProperties` (1)

### `staysOut`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3440` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `out` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4300` | Self: 0.0% (1.1ms) | Total: 0.0% (3.7ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (3)

**Calls:**
- `liveLineFrame` (1)
- `liveLineFrame` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:533` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `steps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4908` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `latestRunSteps` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1446` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `filter` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:633` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `isFailed`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `liveGapLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `tailGap` (1)

### `mergeThoughts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `onlyQuietThoughts` (1)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4633` | Self: 0.0% (1.1ms) | Total: 0.0% (3.7ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (3)

**Calls:**
- `liveShellLabel` (1)
- `liveShellLabel` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:156` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:879` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `topsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `gridMark` (1)

### `/^(turn_end\|turn_result\|status ready)$/`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `check` (1)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `list` (1)

### `incomingContext`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `cutLongRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:40` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:77` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `forEach` (1)

### `takeChangedProgress`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:91` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11022` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3652` | Self: 0.0% (1.1ms) | Total: 0.3% (41.9ms) | Samples: 1

**Called by:**
- `notedLiveShape` (38)

**Calls:**
- `foldBackgroundRuns` (13)
- `foldMessageRuns` (10)
- `foldMessageRuns` (6)
- `foldBackgroundRuns` (3)
- `foldMessageRuns` (2)
- `foldMessageRuns` (1)
- `foldBackgroundRuns` (1)
- `foldBackgroundRuns` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `every` (1)

### `latestRunSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4916` | Self: 0.0% (1.1ms) | Total: 0.0% (5.6ms) | Samples: 1

**Called by:**
- `liveFoldHidesWork` (5)

**Calls:**
- `isQuietThought` (4)

### `canonicalOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `inputPath` (1)

### `earlierRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4828` | Self: 0.0% (1.1ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `liveFoldHidesWork` (2)

**Calls:**
- `namedIn` (1)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3528` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `get`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:28` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `member` (1)

### `runParts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:54` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `cutLongRuns` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12024` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (1)

### `newTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:121` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `prompt` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11172` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `set` (1)

### `(module)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/marked/lib/marked.esm.js:38` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1905` | Self: 0.0% (1.1ms) | Total: 0.0% (4.3ms) | Samples: 1

**Called by:**
- `layoutConversation` (4)

**Calls:**
- `topsIncomingTurn` (1)
- `topsIncomingTurn` (1)
- `topsIncomingTurn` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2988` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2362` | Self: 0.0% (1.1ms) | Total: 0.0% (2.3ms) | Samples: 1

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `drawnTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10584` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3527` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `appendThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:317` | Self: 0.0% (1.1ms) | Total: 0.0% (7.9ms) | Samples: 1

**Called by:**
- `reduceEvent` (7)

**Calls:**
- `copyDataProperties` (4)
- `cloneObject` (2)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:205` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:334` | Self: 0.0% (1.1ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)
- `reduceEvent` (1)

**Calls:**
- `set` (1)

### `promptEndsBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:1913` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9925` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `some` (1)

### `foldTailTurns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3042` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2929` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:421` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `liveCompaction`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4417` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:605` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10487` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts:104` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:432` | Self: 0.0% (1.1ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `runIn` (3)

**Calls:**
- `end` (2)

### `liveLineFrame`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:122` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3991` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:201` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10891` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `topsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1910` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `gridMark` (1)

### `sinceAboveWorked`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:392` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `runIn` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4310` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:419` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2935` | Self: 0.0% (1.1ms) | Total: 0.0% (3.1ms) | Samples: 1

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `copyDataProperties` (2)

### `idleCompactingLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `lineCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `takeChangedProgress`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts:90` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:267` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:795` | Self: 0.0% (1.1ms) | Total: 0.0% (6.9ms) | Samples: 1

**Called by:**
- `advance` (6)

**Calls:**
- `retryTargetAt` (5)

### `seekReplay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2251` | Self: 0.0% (1.1ms) | Total: 3.6% (480.6ms) | Samples: 1

**Called by:**
- `advance` (425)

**Calls:**
- `emit` (412)
- `emit` (10)
- `emit` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:359` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `some` (1)

### `prompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:148` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `longRun` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:282` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10982` | Self: 0.0% (1.1ms) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `includes` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4372` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `pasteRanges`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/promptCollapse.ts:93` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `trim`
`[native code]` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:126` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `list` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:737` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10836` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `readSummaryCheckpoint`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/changes/turnCheckpointSource.ts:18` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:975` | Self: 0.0% (1.1ms) | Total: 0.0% (2.4ms) | Samples: 1

**Called by:**
- `advance` (2)

**Calls:**
- `markRecovered` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10990` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:390` | Self: 0.0% (1.1ms) | Total: 0.0% (3.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (3)

**Calls:**
- `isSendRow` (1)
- `isSendRow` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2309` | Self: 0.0% (1.1ms) | Total: 0.0% (5.5ms) | Samples: 1

**Called by:**
- `shapedTurn` (5)

**Calls:**
- `find` (4)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4203` | Self: 0.0% (1.1ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `advance` (2)

**Calls:**
- `keptPrefix` (1)

### `isStatusKind`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2759` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `isStatusRow` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:747` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:603` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `advance` (1)

### `settingArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts:62` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `experimentArm` (1)

### `sentByChief`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `out`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2568` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `mcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:56` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `subsessionCall` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `findIndex` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10478` | Self: 0.0% (1.1ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `sentByChief` (1)

### `listGrouped`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts:110` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11988` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `emit` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1504` | Self: 0.0% (1.1ms) | Total: 0.1% (16.4ms) | Samples: 1

**Called by:**
- `turnViewFrom` (14)

**Calls:**
- `foldBackgroundRuns` (5)
- `foldBackgroundRuns` (3)
- `foldBackgroundRuns` (2)
- `foldBackgroundRuns` (2)
- `foldBackgroundRuns` (1)

### `nextSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `sorted` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5015` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `every` (1)

### `heightAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `firstToken`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/actionTrace.ts` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `node:events`
`node:events:577` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `anonymous` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:513` | Self: 0.0% (1.1ms) | Total: 0.0% (11.4ms) | Samples: 1

**Called by:**
- `simpleCommands` (10)

**Calls:**
- `readWord` (6)
- `readWord` (2)
- `readWord` (1)

### `foldOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:218` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `check` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:332` | Self: 0.0% (1.1ms) | Total: 0.0% (1.1ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `promptCountAwaited`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:208` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `steeredAsk`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10367` | Self: 0.0% (1.0ms) | Total: 0.0% (4.5ms) | Samples: 1

**Called by:**
- `reduce` (4)

**Calls:**
- `recordedPromptParts` (3)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:386` | Self: 0.0% (1.0ms) | Total: 0.4% (63.6ms) | Samples: 1

**Called by:**
- `reduceEvent` (57)

**Calls:**
- `reduceRun` (47)
- `reduceRun` (4)
- `reduceRun` (2)
- `reduceRun` (2)
- `reduceRun` (1)

### `approvedPlanOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/approvedPlan.ts:17` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `publishedSummary` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:353` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `set` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4286` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4210` | Self: 0.0% (1.0ms) | Total: 0.0% (3.3ms) | Samples: 1

**Called by:**
- `advance` (3)

**Calls:**
- `nextDrawnRow` (1)
- `rowEdge` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9926` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `endedTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11990` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emit` (1)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4629` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3908` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `sameShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1646` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `steadyRows` (1)

### `currentLanguage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `liveShellLabel` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:653` | Self: 0.0% (1.0ms) | Total: 0.0% (6.3ms) | Samples: 1

**Called by:**
- `(anonymous)` (6)

**Calls:**
- `clear` (5)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11942` | Self: 0.0% (1.0ms) | Total: 0.1% (18.2ms) | Samples: 1

**Called by:**
- `emit` (16)

**Calls:**
- `publishedSummary` (2)
- `publishedSummary` (2)
- `publishedSummary` (2)
- `publishedSummary` (2)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)
- `publishedSummary` (1)

### `with`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `nextSeq` (1)

### `isToolDiscoveryNoise`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:11` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `lineCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4678` | Self: 0.0% (1.0ms) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (2)

**Calls:**
- `runningCall` (1)

### `noteNotRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:128` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceRun` (1)

### `noteReadWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11823` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `withSubagentLines`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:441` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `advance` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11710` | Self: 0.0% (1.0ms) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `emitNow` (2)

**Calls:**
- `autoSessionOf` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3012` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4148` | Self: 0.0% (1.0ms) | Total: 0.0% (3.6ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (3)

**Calls:**
- `some` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:180` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `forEach` (1)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:449` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `set` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:616` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `incomingPrompt` (1)

### `isStatusKind`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2760` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `statusEdge` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:685` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2434` | Self: 0.0% (1.0ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

**Calls:**
- `foldsInOrder` (1)

### `firstDateUnchanged`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12011` | Self: 0.0% (1.0ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` | Self: 0.0% (1.0ms) | Total: 0.0% (3.0ms) | Samples: 1

**Called by:**
- `some` (3)

**Calls:**
- `awaitsPermission` (2)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:960` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `advance` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:255` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `runSimulation` (1)

### `keptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:100` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `startsSession`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1415` | Self: 0.0% (1.0ms) | Total: 0.0% (4.0ms) | Samples: 1

**Called by:**
- `reduce` (4)

**Calls:**
- `some` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10853` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `replyFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:97` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `foldBackgroundRuns` (1)

### `visibleToolItems`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:23` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `hidesEveryCall` (1)

### `prevDrawnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:869` | Self: 0.0% (1.0ms) | Total: 0.0% (9.9ms) | Samples: 1

**Called by:**
- `advance` (9)

**Calls:**
- `appendLaneNotice` (8)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11973` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emit` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:259` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:788` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `advance` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11966` | Self: 0.0% (1.0ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (1)

### `endsDrawingRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `endedBackgroundTurns` (1)

### `stopSeesTurnOpen`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9370` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `compactPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4454` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `headsOwnTurn` (1)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:128` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `list` (1)

### `withSender`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:389` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `formerNamesOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sessionList.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `publishedSummary` (1)

### `prefixFlatMap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:145` | Self: 0.0% (1.0ms) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `read` (2)

**Calls:**
- `(anonymous)` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:408` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `cachedToolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `activityFindings` (1)

### `foldedRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:171` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `foldMessageRuns` (1)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:621` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `settleCompactions` (1)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4998` | Self: 0.0% (1.0ms) | Total: 0.0% (10.6ms) | Samples: 1

**Called by:**
- `answerAt` (8)
- `repliesIn` (2)

**Calls:**
- `isWorkNarration` (5)
- `every` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9931` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `afterHead`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:69` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `withoutRelayLabelOfMessage` (1)

### `drawnAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `check` (1)

### `isLiveThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1892` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `rowGridMark` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `sessionUpdate`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/records.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `markTranscriptSummaryVersion`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:440` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `sorted` (1)

### `isIncomingRunLine`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2867` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `isLineRow` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:332` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `workKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3352` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `stuckAttention`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/loopEpisode.ts:35` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `publishedSummary` (1)

### `noteKeptPrefix`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:45` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `sorted` (1)

### `/"(?:[^"\\]\|\\.)*"\|'[^']*'/g`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `callText` (1)

### `matchAll`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `toolFindings` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `member` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11108` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11928` | Self: 0.0% (1.0ms) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3016` | Self: 0.0% (1.0ms) | Total: 0.0% (3.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `endedTail` (1)
- `endedTail` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:757` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `stringify`
`[native code]` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `mergeToolItem` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2290` | Self: 0.0% (1.0ms) | Total: 0.0% (5.3ms) | Samples: 1

**Called by:**
- `shapedTurn` (5)

**Calls:**
- `findIndex` (4)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4242` | Self: 0.0% (1.0ms) | Total: 0.0% (4.4ms) | Samples: 1

**Called by:**
- `advance` (4)

**Calls:**
- `MessagePlacement` (3)

### `unsentTaken`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13259` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `readWord`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:534` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `lex` (1)

### `isLineRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `isReceivedLine` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11872` | Self: 0.0% (1.0ms) | Total: 0.0% (3.0ms) | Samples: 1

**Called by:**
- `emit` (3)

**Calls:**
- `clearTimeout` (2)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11686` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `putOrder`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:48` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `set` (1)

### `appendThought`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:318` | Self: 0.0% (1.0ms) | Total: 0.0% (10.8ms) | Samples: 1

**Called by:**
- `reduceEvent` (10)

**Calls:**
- `copyDataProperties` (9)

### `dropOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:589` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `delete` (1)

### `citeBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9487` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3671` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5018` | Self: 0.0% (1.0ms) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `every` (2)

**Calls:**
- `/^(?:(?:let me\|i['\u2019]ll\|i will) (?:check\|read\|look\|inspect\|search\|run\|test\|review\|verify\|wait)\|(?:i['\u2019]m \|i am )?(?:checking\|reading\|looking\|inspecting\|searching\|running\|testing\|reviewing\|verifying\|waiting))\b/i` (1)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1904` | Self: 0.0% (1.0ms) | Total: 0.0% (5.7ms) | Samples: 1

**Called by:**
- `layoutConversation` (5)

**Calls:**
- `headsIncomingTurn` (3)
- `headsIncomingTurn` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4583` | Self: 0.0% (1.0ms) | Total: 0.0% (8.4ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (8)

**Calls:**
- `filter` (4)
- `sort` (3)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:106` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10694` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `turnChangedFiles`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:371` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `compactionRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:622` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `settleCompactions` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2879` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10583` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `isStatusKind`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2766` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `statusEdge` (1)

### `isRetryablePrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:258` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `retryTargetAt` (1)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:425` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduce` (1)

### `isEdit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:359` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `filter` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4404` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `turnTotals`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11274` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:933` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `emitNow` (1)

### `update`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:37` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `toolEnd` (1)

### `isButtonFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4268` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `compound`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:132` | Self: 0.0% (1.0ms) | Total: 0.0% (5.5ms) | Samples: 1

**Called by:**
- `list` (5)

**Calls:**
- `every` (4)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1948` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:448` | Self: 0.0% (1.0ms) | Total: 0.0% (1.0ms) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:383` | Self: 0.0% (999us) | Total: 0.0% (3.1ms) | Samples: 1

**Called by:**
- `(anonymous)` (3)

**Calls:**
- `opensTurn` (2)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:82` | Self: 0.0% (997us) | Total: 0.0% (997us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1445` | Self: 0.0% (997us) | Total: 0.0% (997us) | Samples: 1

**Called by:**
- `filter` (1)

### `sendingTo`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (997us) | Total: 0.0% (997us) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `isLiveStep`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (996us) | Total: 0.0% (996us) | Samples: 1

**Called by:**
- `rowGridMark` (1)

### `subsessionCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts:97` | Self: 0.0% (996us) | Total: 0.0% (996us) | Samples: 1

**Called by:**
- `startOf` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:749` | Self: 0.0% (995us) | Total: 0.0% (995us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1520` | Self: 0.0% (994us) | Total: 0.0% (994us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2546` | Self: 0.0% (992us) | Total: 0.0% (992us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `views`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:917` | Self: 0.0% (992us) | Total: 0.0% (992us) | Samples: 1

**Called by:**
- `publishedSubagentViews` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10373` | Self: 0.0% (991us) | Total: 0.0% (991us) | Samples: 1

**Called by:**
- `reduce` (1)

### `/\s+/`
`[native code]` | Self: 0.0% (990us) | Total: 0.0% (990us) | Samples: 1

**Called by:**
- `isPullRequestCommand` (1)

### `appendLaneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:596` | Self: 0.0% (989us) | Total: 0.0% (8.8ms) | Samples: 1

**Called by:**
- `turnViewFrom` (8)

**Calls:**
- `noticeOf` (3)
- `noticeOf` (2)
- `noticeOf` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3443` | Self: 0.0% (988us) | Total: 0.0% (988us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `spanTimes`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:83` | Self: 0.0% (988us) | Total: 0.0% (988us) | Samples: 1

**Called by:**
- `wallSpan` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:525` | Self: 0.0% (987us) | Total: 0.0% (2.2ms) | Samples: 1

**Called by:**
- `(anonymous)` (2)

**Calls:**
- `foldOf` (1)

### `continuationStart`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4243` | Self: 0.0% (987us) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `turnClock` (2)

**Calls:**
- `isVisiblyEmptyMessage` (1)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4631` | Self: 0.0% (984us) | Total: 0.0% (984us) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `foldsAsWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2168` | Self: 0.0% (983us) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `shapeTurn` (2)

**Calls:**
- `isAgentPrompt` (1)

### `repliesOnly`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1681` | Self: 0.0% (981us) | Total: 0.0% (981us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `markBackgroundCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11154` | Self: 0.0% (976us) | Total: 0.0% (976us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `sessionEntryList`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11633` | Self: 0.0% (975us) | Total: 0.0% (975us) | Samples: 1

**Called by:**
- `emitNow` (1)

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3849` | Self: 0.0% (974us) | Total: 0.0% (974us) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10943` | Self: 0.0% (973us) | Total: 0.0% (973us) | Samples: 1

**Called by:**
- `reduce` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1999` | Self: 0.0% (973us) | Total: 0.0% (973us) | Samples: 1

**Called by:**
- `flatIntoArrayWithCallback` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10876` | Self: 0.0% (972us) | Total: 0.0% (972us) | Samples: 1

**Called by:**
- `reduce` (1)

### `runningCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` | Self: 0.0% (972us) | Total: 0.0% (972us) | Samples: 1

**Called by:**
- `lineCall` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10993` | Self: 0.0% (972us) | Total: 0.0% (5.4ms) | Samples: 1

**Called by:**
- `reduce` (5)

**Calls:**
- `findIndex` (4)

### `withoutReadWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3749` | Self: 0.0% (971us) | Total: 0.0% (2.1ms) | Samples: 1

**Called by:**
- `shapeLiveTurn` (2)

**Calls:**
- `some` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12014` | Self: 0.0% (971us) | Total: 0.0% (971us) | Samples: 1

**Called by:**
- `emit` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10028` | Self: 0.0% (971us) | Total: 0.0% (971us) | Samples: 1

**Called by:**
- `reduce` (1)

### `keepOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:343` | Self: 0.0% (971us) | Total: 0.0% (971us) | Samples: 1

**Called by:**
- `set` (1)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:424` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `pullRequestRowKey` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2577` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10746` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `reduce` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:786` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `advance` (1)

### `trimPreparedRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (970us) | Total: 0.0% (970us) | Samples: 1

**Called by:**
- `layoutConversation` (1)

### `isSendRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` | Self: 0.0% (969us) | Total: 0.0% (969us) | Samples: 1

**Called by:**
- `check` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11191` | Self: 0.0% (968us) | Total: 0.0% (968us) | Samples: 1

**Called by:**
- `forEach` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1968` | Self: 0.0% (967us) | Total: 0.0% (967us) | Samples: 1

**Called by:**
- `map` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (967us) | Total: 0.0% (967us) | Samples: 1

**Called by:**
- `emit` (1)

### `publishRowSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts:104` | Self: 0.0% (966us) | Total: 0.0% (966us) | Samples: 1

**Called by:**
- `sorted` (1)

### `getRandomValues`
`[native code]` | Self: 0.0% (964us) | Total: 0.0% (964us) | Samples: 1

**Called by:**
- `chatRowsNamer` (1)

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3839` | Self: 0.0% (963us) | Total: 0.0% (963us) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11035` | Self: 0.0% (962us) | Total: 0.0% (962us) | Samples: 1

**Called by:**
- `reduce` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4206` | Self: 0.0% (961us) | Total: 0.0% (1.9ms) | Samples: 1

**Called by:**
- `advance` (2)

**Calls:**
- `hidesEveryCall` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:394` | Self: 0.0% (961us) | Total: 0.0% (961us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `node:fs`
`node:fs:538` | Self: 0.0% (957us) | Total: 0.0% (957us) | Samples: 1

### `subsessionCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts` | Self: 0.0% (957us) | Total: 0.0% (957us) | Samples: 1

**Called by:**
- `startOf` (1)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4552` | Self: 0.0% (954us) | Total: 0.0% (954us) | Samples: 1

**Called by:**
- `codexLiveTurn` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:382` | Self: 0.0% (953us) | Total: 0.0% (953us) | Samples: 1

**Called by:**
- `runIn` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4402` | Self: 0.0% (952us) | Total: 0.0% (952us) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `rowAirLook`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` | Self: 0.0% (951us) | Total: 0.0% (951us) | Samples: 1

**Called by:**
- `transcriptLineRow` (1)

### `isBeforeFooter`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2741` | Self: 0.0% (950us) | Total: 0.0% (950us) | Samples: 1

**Called by:**
- `keepsReplyRoom` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4873` | Self: 0.0% (950us) | Total: 0.0% (950us) | Samples: 1

**Called by:**
- `shapeLiveRows` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1484` | Self: 0.0% (949us) | Total: 3.7% (495.5ms) | Samples: 1

**Called by:**
- `turnViewFrom` (449)

**Calls:**
- `notedLiveShape` (254)
- `notedLiveShape` (43)
- `shapeTurn` (13)
- `shapeTurn` (9)
- `shapeTurn` (8)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (6)
- `shapeTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (5)
- `shapeTurn` (4)
- `shapeTurn` (4)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (3)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (2)
- `shapeTurn` (1)
- `shapedLiveTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `notedLiveShape` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)
- `shapeTurn` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:436` | Self: 0.0% (945us) | Total: 0.0% (945us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `endedTail`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3206` | Self: 0.0% (943us) | Total: 0.0% (943us) | Samples: 1

**Called by:**
- `shapeTurn` (1)

### `autoSessionOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/autoSession/autoSession.ts:53` | Self: 0.0% (942us) | Total: 0.0% (942us) | Samples: 1

**Called by:**
- `publishedSummary` (1)

### `record`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:112` | Self: 0.0% (940us) | Total: 0.0% (940us) | Samples: 1

**Called by:**
- `forEach` (1)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4997` | Self: 0.0% (939us) | Total: 0.0% (939us) | Samples: 1

**Called by:**
- `repliesIn` (1)

### `liveWrapUp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3844` | Self: 0.0% (939us) | Total: 0.0% (939us) | Samples: 1

**Called by:**
- `shapeLiveTurn` (1)

### `shapedLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3641` | Self: 0.0% (938us) | Total: 0.0% (938us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:936` | Self: 0.0% (938us) | Total: 0.0% (938us) | Samples: 1

**Called by:**
- `advance` (1)

### `subagentsLeft`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:1358` | Self: 0.0% (938us) | Total: 0.0% (938us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1453` | Self: 0.0% (937us) | Total: 0.1% (16.3ms) | Samples: 1

**Called by:**
- `turnViewFrom` (15)

**Calls:**
- `harnessIntoStretches` (4)
- `answeringPerson` (4)
- `answeringPerson` (2)
- `answeringPerson` (1)
- `harnessIntoStretches` (1)
- `answeringPerson` (1)
- `harnessIntoStretches` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:468` | Self: 0.0% (935us) | Total: 0.0% (935us) | Samples: 1

**Called by:**
- `simpleCommands` (1)

### `callText`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:133` | Self: 0.0% (934us) | Total: 0.0% (934us) | Samples: 1

**Called by:**
- `pullRequestSourceCommand` (1)

### `settleNextSteps`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1166` | Self: 0.0% (932us) | Total: 0.0% (932us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `cutLongRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts:32` | Self: 0.0% (932us) | Total: 0.0% (2.0ms) | Samples: 1

**Called by:**
- `shapedTurn` (1)
- `notedLiveShape` (1)

**Calls:**
- `runParts` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:511` | Self: 0.0% (930us) | Total: 0.0% (930us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `out`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2570` | Self: 0.0% (928us) | Total: 0.0% (928us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `isPlumbingCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` | Self: 0.0% (928us) | Total: 0.0% (928us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `footerEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` | Self: 0.0% (928us) | Total: 0.0% (928us) | Samples: 1

**Called by:**
- `rowEdge` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10978` | Self: 0.0% (927us) | Total: 0.0% (927us) | Samples: 1

**Called by:**
- `reduce` (1)

### `afterSends`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4495` | Self: 0.0% (927us) | Total: 0.0% (927us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:699` | Self: 0.0% (926us) | Total: 0.0% (926us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10989` | Self: 0.0% (926us) | Total: 0.0% (1.8ms) | Samples: 1

**Called by:**
- `reduce` (2)

**Calls:**
- `isPlumbingCall` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11029` | Self: 0.0% (926us) | Total: 0.0% (5.7ms) | Samples: 1

**Called by:**
- `reduce` (5)

**Calls:**
- `filter` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` | Self: 0.0% (925us) | Total: 0.0% (925us) | Samples: 1

**Called by:**
- `some` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11975` | Self: 0.0% (924us) | Total: 0.0% (4.4ms) | Samples: 1

**Called by:**
- `emit` (4)

**Calls:**
- `includes` (2)
- `copyDataProperties` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1972` | Self: 0.0% (924us) | Total: 0.0% (924us) | Samples: 1

**Called by:**
- `map` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:770` | Self: 0.0% (923us) | Total: 0.0% (923us) | Samples: 1

**Called by:**
- `advance` (1)

### `max`
`[native code]` | Self: 0.0% (923us) | Total: 0.0% (923us) | Samples: 1

**Called by:**
- `retainVisibleReplies` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:725` | Self: 0.0% (922us) | Total: 0.1% (22.9ms) | Samples: 1

**Called by:**
- `advance` (20)

**Calls:**
- `slice` (19)

### `runIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:126` | Self: 0.0% (921us) | Total: 0.3% (46.8ms) | Samples: 1

**Called by:**
- `reduceRun` (42)

**Calls:**
- `simpleCommands` (28)
- `simpleCommands` (4)
- `simpleCommands` (3)
- `simpleCommands` (1)
- `simpleCommands` (1)
- `simpleCommands` (1)
- `simpleCommands` (1)
- `simpleCommands` (1)
- `simpleCommands` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:514` | Self: 0.0% (921us) | Total: 0.0% (921us) | Samples: 1

**Called by:**
- `simpleCommands` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1403` | Self: 0.0% (917us) | Total: 0.0% (917us) | Samples: 1

**Called by:**
- `turnViewFrom` (1)

### `isTakeaway`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4996` | Self: 0.0% (915us) | Total: 0.0% (915us) | Samples: 1

**Called by:**
- `answerAt` (1)

### `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g`
`[native code]` | Self: 0.0% (913us) | Total: 0.0% (913us) | Samples: 1

**Called by:**
- `toolFindings` (1)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:97` | Self: 0.0% (912us) | Total: 0.0% (912us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `stopSeesTurnOpen`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` | Self: 0.0% (912us) | Total: 0.0% (912us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:981` | Self: 0.0% (911us) | Total: 0.0% (911us) | Samples: 1

**Called by:**
- `advance` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` | Self: 0.0% (906us) | Total: 0.0% (906us) | Samples: 1

**Called by:**
- `reduceEvent` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:196` | Self: 0.0% (904us) | Total: 0.0% (904us) | Samples: 1

**Called by:**
- `cachedToolFindings` (1)

### `isReply`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts` | Self: 0.0% (903us) | Total: 0.0% (903us) | Samples: 1

**Called by:**
- `(anonymous)` (1)

### `laneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts` | Self: 0.0% (902us) | Total: 0.0% (902us) | Samples: 1

**Called by:**
- `noticeOf` (1)

### `isStatusKind`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2755` | Self: 0.0% (899us) | Total: 0.0% (899us) | Samples: 1

**Called by:**
- `isStatusRow` (1)

### `simpleCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:427` | Self: 0.0% (897us) | Total: 0.0% (897us) | Samples: 1

**Called by:**
- `runIn` (1)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2186` | Self: 0.0% (897us) | Total: 0.0% (897us) | Samples: 1

**Called by:**
- `shapedTurn` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:505` | Self: 0.0% (896us) | Total: 0.1% (15.0ms) | Samples: 1

**Called by:**
- `turnViewFrom` (14)

**Calls:**
- `Set` (8)
- `map` (5)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9959` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `citeBackground` (1)
- `citeBackground` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:877` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `bareWorked` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:376` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `set` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:922` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `emitNow` (2)

**Calls:**
- `min` (1)
- `markOneRowChange` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1443` | Self: 0.0% (0us) | Total: 0.0% (6.5ms) | Samples: 0

**Called by:**
- `turnViewFrom` (6)

**Calls:**
- `filter` (6)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1534` | Self: 0.0% (0us) | Total: 0.0% (5.5ms) | Samples: 0

**Called by:**
- `turnViewFrom` (5)

**Calls:**
- `findIndex` (3)
- `isAgentPrompt` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9962` | Self: 0.0% (0us) | Total: 0.0% (3.5ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `chatThread` (3)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:5790` | Self: 0.0% (0us) | Total: 0.0% (3.5ms) | Samples: 0

**Called by:**
- `AcpmuxDirectClient` (2)

**Calls:**
- `ChatSource` (1)
- `ChatSource` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:703` | Self: 0.0% (0us) | Total: 0.1% (20.6ms) | Samples: 0

**Called by:**
- `(anonymous)` (18)

**Calls:**
- `checkIntegrity` (15)
- `checkIntegrity` (2)
- `checkIntegrity` (1)

### `umbrellaSteers`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5202` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `steeredLiveTurn` (1)

**Calls:**
- `experimentArm` (1)

### `wallSpan`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts:168` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `turnClock` (1)

**Calls:**
- `min` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:242` | Self: 0.0% (0us) | Total: 0.0% (6.8ms) | Samples: 0

**Called by:**
- `runSimulation` (5)

**Calls:**
- `replay` (3)
- `replay` (1)
- `replay` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1797` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `some` (1)

**Calls:**
- `isReply` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:798` | Self: 0.0% (0us) | Total: 0.1% (14.9ms) | Samples: 0

**Called by:**
- `(anonymous)` (13)

**Calls:**
- `filter` (13)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:436` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `trimmed` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10061` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `stopRunning` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:108` | Self: 0.0% (0us) | Total: 0.0% (5.8ms) | Samples: 0

**Called by:**
- `forEach` (5)

**Calls:**
- `paragraphs` (3)
- `paragraphs` (1)
- `paragraphs` (1)

### `renderRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3359` | Self: 0.0% (0us) | Total: 0.0% (2.4ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `flatMap` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2440` | Self: 0.0% (0us) | Total: 0.0% (5.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (5)

**Calls:**
- `turnClock` (4)
- `turnClock` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:768` | Self: 0.0% (0us) | Total: 0.0% (9.7ms) | Samples: 0

**Called by:**
- `advance` (9)

**Calls:**
- `experimentArm` (7)
- `experimentArm` (2)

### `toolEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:503` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `tool` (1)

**Calls:**
- `update` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11043` | Self: 0.0% (0us) | Total: 0.0% (1.3ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `backgroundTask` (1)

### `keepsRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4885` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `shape` (2)

**Calls:**
- `some` (2)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:915` | Self: 0.0% (0us) | Total: 0.0% (966us) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `publishRowSeq` (1)

### `gridLength`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:5` | Self: 0.0% (0us) | Total: 0.3% (47.6ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `find` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:581` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `ownerRecord` (1)

### `emit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11618` | Self: 0.0% (0us) | Total: 3.5% (465.8ms) | Samples: 0

**Called by:**
- `seekReplay` (412)

**Calls:**
- `emitNow` (257)
- `emitNow` (16)
- `emitNow` (5)
- `emitNow` (5)
- `emitNow` (5)
- `emitNow` (5)
- `emitNow` (5)
- `emitNow` (5)
- `emitNow` (5)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (4)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (3)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (2)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)
- `emitNow` (1)

### `replay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2215` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `createSimulation` (1)

**Calls:**
- `sort` (1)

### `require`
`[native code]` | Self: 0.0% (0us) | Total: 0.4% (53.8ms) | Samples: 0

**Called by:**
- `bound require` (1)

**Calls:**
- `anonymous` (1)

### `bound require`
`[native code]` | Self: 0.0% (0us) | Total: 0.4% (53.8ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `require` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3362` | Self: 0.0% (0us) | Total: 0.0% (967us) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (1)

**Calls:**
- `renderCall` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:199` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `copyDataProperties` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2637` | Self: 0.0% (0us) | Total: 0.0% (7.4ms) | Samples: 0

**Called by:**
- `shapedTurn` (6)
- `notedLiveShape` (1)

**Calls:**
- `shownAgentNames` (6)
- `shownAgentNames` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9909` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `unsentTaken` (1)
- `unsentTaken` (1)

### `offersShown`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/offer/offersShown.ts:19` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `shownQueue` (3)

**Calls:**
- `experimentArm` (2)
- `experimentArm` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:27` | Self: 0.0% (0us) | Total: 0.0% (8.9ms) | Samples: 0

**Called by:**
- `shellCommands` (8)

**Calls:**
- `compound` (5)
- `compound` (1)
- `compound` (1)
- `compound` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10647` | Self: 0.0% (0us) | Total: 0.0% (5.3ms) | Samples: 0

**Called by:**
- `reduce` (5)

**Calls:**
- `compactionRows` (4)
- `compactionRows` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2481` | Self: 0.0% (0us) | Total: 0.1% (14.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (9)
- `notedLiveShape` (4)

**Calls:**
- `repliesIn` (7)
- `repliesIn` (5)
- `repliesIn` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:165` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `inputPath` (1)

### `shownQueue`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13920` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `emitNow` (3)

**Calls:**
- `offersShown` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10471` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `set` (2)
- `set` (1)

### `bgDoneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/bgDoneNotice.ts:22` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `startsWith` (2)

### `activityFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:405` | Self: 0.0% (0us) | Total: 0.4% (53.1ms) | Samples: 0

**Called by:**
- `rowFindings` (49)

**Calls:**
- `cachedToolFindings` (48)
- `cachedToolFindings` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10664` | Self: 0.0% (0us) | Total: 0.0% (7.7ms) | Samples: 0

**Called by:**
- `reduce` (7)

**Calls:**
- `settleCompactions` (7)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:7` | Self: 0.0% (0us) | Total: 0.0% (957us) | Samples: 0

**Called by:**
- `pullRequestSourceCommand` (1)

**Calls:**
- `replace` (1)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:298` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `has` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:199` | Self: 0.0% (0us) | Total: 0.1% (25.6ms) | Samples: 0

**Called by:**
- `cachedToolFindings` (23)

**Calls:**
- `pullRequestSourceCommand` (23)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:801` | Self: 0.0% (0us) | Total: 0.0% (5.9ms) | Samples: 0

**Called by:**
- `advance` (5)

**Calls:**
- `sameIds` (5)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3796` | Self: 0.0% (0us) | Total: 0.0% (4.1ms) | Samples: 0

**Called by:**
- `liveTurn` (4)

**Calls:**
- `liveWrapUp` (1)
- `liveWrapUp` (1)
- `liveWrapUp` (1)
- `liveWrapUp` (1)

### `withSubagentLines`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts:448` | Self: 0.0% (0us) | Total: 0.2% (29.6ms) | Samples: 0

**Called by:**
- `advance` (27)

**Calls:**
- `read` (7)
- `read` (7)
- `read` (7)
- `read` (4)
- `read` (1)
- `read` (1)

### `repliesIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2070` | Self: 0.0% (0us) | Total: 0.0% (7.8ms) | Samples: 0

**Called by:**
- `shapeTurn` (7)

**Calls:**
- `some` (4)
- `isWork` (2)
- `isWork` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4256` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `advance` (3)

**Calls:**
- `prevDrawnRow` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2398` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)
- `shapedTurn` (1)

**Calls:**
- `lastWrapUp` (2)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:850` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `tool` (1)

### `paragraphs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:54` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `(anonymous)` (3)

**Calls:**
- `map` (3)

### `ChatRowsHost`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/host.ts:67` | Self: 0.0% (0us) | Total: 0.0% (964us) | Samples: 0

**Called by:**
- `ChatSource` (1)

**Calls:**
- `chatRowsNamer` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:614` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `preserveScrollAnchorTop` (1)

### `notedLiveShape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3675` | Self: 0.0% (0us) | Total: 0.3% (47.5ms) | Samples: 0

**Called by:**
- `shapedTurn` (43)

**Calls:**
- `(anonymous)` (38)
- `cutLongRuns` (3)
- `cutLongRuns` (1)
- `cutLongRuns` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:954` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `isFailed` (1)

### `ChatSource`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts:101` | Self: 0.0% (0us) | Total: 0.0% (964us) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `ChatRowsHost` (1)

### `cachedToolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:358` | Self: 0.0% (0us) | Total: 0.3% (52.1ms) | Samples: 0

**Called by:**
- `activityFindings` (48)

**Calls:**
- `toolFindings` (23)
- `toolFindings` (12)
- `toolFindings` (6)
- `toolFindings` (3)
- `toolFindings` (1)
- `toolFindings` (1)
- `toolFindings` (1)
- `toolFindings` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2468` | Self: 0.0% (0us) | Total: 0.0% (4.8ms) | Samples: 0

**Called by:**
- `shapedTurn` (4)

**Calls:**
- `steeredAsk` (2)
- `steeredAsk` (1)
- `steeredAsk` (1)

### `publishedSubagentViews`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:15979` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `emitNow` (3)

**Calls:**
- `views` (1)
- `views` (1)
- `views` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10678` | Self: 0.0% (0us) | Total: 0.0% (4.5ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `delete` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10942` | Self: 0.0% (0us) | Total: 0.0% (5.7ms) | Samples: 0

**Called by:**
- `reduce` (5)

**Calls:**
- `endAssistantSegment` (5)

### `claudeInPlace`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:67` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `turnFoldStyle` (1)

**Calls:**
- `experimentArm` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:283` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `longRun` (4)

**Calls:**
- `forEach` (3)
- `chunked` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10947` | Self: 0.0% (0us) | Total: 0.1% (17.7ms) | Samples: 0

**Called by:**
- `reduce` (17)

**Calls:**
- `set` (8)
- `set` (3)
- `set` (2)
- `set` (2)
- `set` (1)
- `set` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2020` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `gridMark` (4)

**Calls:**
- `isStepRow` (2)
- `isStepRow` (1)
- `isStepRow` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10059` | Self: 0.0% (0us) | Total: 0.0% (938us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `subagentsLeft` (1)

### `node:readline`
`node:readline:2` | Self: 0.0% (0us) | Total: 0.1% (19.9ms) | Samples: 0

**Calls:**
- `anonymous` (1)

### `isStepRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1878` | Self: 0.0% (0us) | Total: 0.0% (917us) | Samples: 0

**Called by:**
- `rowGridMark` (1)

**Calls:**
- `isWorkedLine` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11887` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `emit` (3)

**Calls:**
- `find` (3)

### `ChatSource`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/chatSource.ts:103` | Self: 0.0% (0us) | Total: 0.0% (2.6ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `addChatRowsHost` (1)

### `parseJSON`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:584` | Self: 0.0% (0us) | Total: 0.0% (6.9ms) | Samples: 0

**Called by:**
- `readMcpCall` (7)

**Calls:**
- `parse` (7)

### `runIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:127` | Self: 0.0% (0us) | Total: 0.0% (5.3ms) | Samples: 0

**Called by:**
- `reduceRun` (5)

**Calls:**
- `unwrap` (2)
- `unwrap` (2)
- `slice` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10354` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `offerResult` (1)
- `offerResult` (1)

### `tool`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:494` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `toolEnd` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3787` | Self: 0.0% (0us) | Total: 0.0% (7.5ms) | Samples: 0

**Called by:**
- `liveTurn` (7)

**Calls:**
- `filter` (7)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:283` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `sameMembers` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1973` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `map` (1)

**Calls:**
- `copyDataProperties` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11927` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `emit` (3)

**Calls:**
- `publishedSubagentViews` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10411` | Self: 0.0% (0us) | Total: 0.0% (3.7ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `answeredInChat` (1)
- `answeredInChat` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2022` | Self: 0.0% (0us) | Total: 0.0% (996us) | Samples: 0

**Called by:**
- `gridMark` (1)

**Calls:**
- `isLiveStep` (1)

### `node:readline`
`node:readline:11` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Calls:**
- `anonymous` (2)

### `pullRequestSourceCommand`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:136` | Self: 0.0% (0us) | Total: 0.1% (25.6ms) | Samples: 0

**Called by:**
- `toolFindings` (23)

**Calls:**
- `shellCommands` (12)
- `callText` (4)
- `shellCommands` (3)
- `callText` (2)
- `callText` (1)
- `shellCommands` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10772` | Self: 0.0% (0us) | Total: 0.0% (7.6ms) | Samples: 0

**Called by:**
- `reduce` (7)

**Calls:**
- `reduceLiveState` (5)
- `reduceLiveState` (2)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:380` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `layoutConversation` (1)

**Calls:**
- `liveStepGap` (1)

### `dropOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:604` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `delete` (1)

**Calls:**
- `splice` (1)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:195` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `exitCode` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10278` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `bgDoneNotice` (2)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2018` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `gridMark` (2)

**Calls:**
- `isEditCard` (2)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4060` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `ownSteerIn` (1)

### `endedBackgroundTurns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3261` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `endsDrawingRows` (1)

### `experimentArm`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts:96` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `turnArms` (1)
- `offersShown` (1)
- `turnArms` (1)

**Calls:**
- `settingArms` (2)
- `settingArms` (1)

### `startOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts:33` | Self: 0.0% (0us) | Total: 0.1% (16.9ms) | Samples: 0

**Called by:**
- `startedTasks` (16)

**Calls:**
- `subsessionCall` (14)
- `subsessionCall` (1)
- `subsessionCall` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12007` | Self: 0.0% (0us) | Total: 0.0% (917us) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `copyDataProperties` (1)

### `inputPath`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:62` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `mergeToolItem` (1)

**Calls:**
- `canonicalOf` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11910` | Self: 0.0% (0us) | Total: 0.0% (4.6ms) | Samples: 0

**Called by:**
- `emit` (4)

**Calls:**
- `markAgentProgressSource` (4)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3789` | Self: 0.0% (0us) | Total: 0.0% (4.4ms) | Samples: 0

**Called by:**
- `liveTurn` (4)

**Calls:**
- `some` (4)

### `onlyQuietThoughts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:3459` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)
- `drawsNoWork` (1)

**Calls:**
- `mergeThoughts` (1)
- `mergeThoughts` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10477` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4560` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `liveClock` (1)

**Calls:**
- `dated` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` | Self: 0.0% (0us) | Total: 0.0% (8.2ms) | Samples: 0

**Called by:**
- `filter` (8)

**Calls:**
- `isPullRequestCommand` (6)
- `isPullRequestCommand` (2)

### `noticeBody`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:218` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `provenanceNotice` (1)

**Calls:**
- `test` (1)

### `nextSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:944` | Self: 0.0% (0us) | Total: 0.2% (37.8ms) | Samples: 0

**Called by:**
- `sorted` (33)

**Calls:**
- `with` (17)
- `with` (14)
- `with` (1)
- `with` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2693` | Self: 0.0% (0us) | Total: 0.0% (7.1ms) | Samples: 0

**Called by:**
- `notedLiveShape` (5)
- `shapedTurn` (1)

**Calls:**
- `flatMap` (4)
- `flatIntoArrayWithCallback` (2)

### `mergeToolItem`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:187` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `stringify` (1)

### `rowFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:423` | Self: 0.0% (0us) | Total: 0.4% (61.3ms) | Samples: 0

**Called by:**
- `pullRequestRowKey` (57)

**Calls:**
- `activityFindings` (49)
- `activityFindings` (3)
- `activityFindings` (2)
- `activityFindings` (2)
- `activityFindings` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2663` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `headsOwnTurn` (1)

### `isStepRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1879` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `rowGridMark` (1)

**Calls:**
- `isLineRow` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4319` | Self: 0.0% (0us) | Total: 0.0% (1.3ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `drawsNothing` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:332` | Self: 0.0% (0us) | Total: 0.2% (34.0ms) | Samples: 0

**Called by:**
- `(anonymous)` (31)

**Calls:**
- `withSubagentLines` (27)
- `withSubagentLines` (2)
- `withSubagentLines` (1)
- `withSubagentLines` (1)

### `lex`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:499` | Self: 0.0% (0us) | Total: 0.0% (6.1ms) | Samples: 0

**Called by:**
- `simpleCommands` (6)

**Calls:**
- `find` (6)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:21` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `mergeToolItem` (2)

**Calls:**
- `Map` (2)

### `backgroundTask`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts:98` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `copyDataProperties` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2439` | Self: 0.0% (0us) | Total: 0.0% (5.9ms) | Samples: 0

**Called by:**
- `notedLiveShape` (3)
- `shapedTurn` (2)

**Calls:**
- `turnWork` (4)
- `turnWork` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10737` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10714` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `set` (1)
- `set` (1)
- `set` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10288` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `stopSeesTurnOpen` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1787` | Self: 0.0% (0us) | Total: 0.0% (4.3ms) | Samples: 0

**Called by:**
- `some` (4)

**Calls:**
- `renderCall` (4)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10577` | Self: 0.0% (0us) | Total: 0.0% (912us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `stopSeesTurnOpen` (1)

### `mergeThoughts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts:39` | Self: 0.0% (0us) | Total: 0.0% (925us) | Samples: 0

**Called by:**
- `onlyQuietThoughts` (1)

**Calls:**
- `some` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2723` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)

**Calls:**
- `copyDataProperties` (1)

### `emit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11612` | Self: 0.0% (0us) | Total: 0.0% (11.5ms) | Samples: 0

**Called by:**
- `seekReplay` (10)

**Calls:**
- `pageShown` (10)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:724` | Self: 0.0% (0us) | Total: 0.1% (23.6ms) | Samples: 0

**Called by:**
- `advance` (21)

**Calls:**
- `slice` (21)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1379` | Self: 0.0% (0us) | Total: 0.0% (4.4ms) | Samples: 0

**Called by:**
- `turnViewFrom` (4)

**Calls:**
- `experimentArm` (2)
- `experimentArm` (2)

### `unwrap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts:156` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `runIn` (2)

**Calls:**
- `base` (2)

### `answerAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1807` | Self: 0.0% (0us) | Total: 0.0% (10.7ms) | Samples: 0

**Called by:**
- `foldSegments` (10)

**Calls:**
- `isTakeaway` (8)
- `isTakeaway` (1)
- `isTakeaway` (1)

### `transcriptGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:348` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `layoutConversation` (1)

**Calls:**
- `footerWorkingGapLook` (1)

### `provenanceNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts:197` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `promptOf` (2)

**Calls:**
- `noticeBody` (1)
- `noticeBody` (1)

### `steeredLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4059` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `umbrellaSteers` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:285` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `(anonymous)` (2)

**Calls:**
- `foldedRun` (1)
- `foldedRun` (1)

### `readMcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:69` | Self: 0.0% (0us) | Total: 0.0% (6.9ms) | Samples: 0

**Called by:**
- `mcpCall` (7)

**Calls:**
- `parseJSON` (7)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:928` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `emitNow` (3)

**Calls:**
- `publish` (3)

### `visit`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts:29` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `layoutConversation` (2)

**Calls:**
- `hasMessage` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:668` | Self: 0.0% (0us) | Total: 1.6% (213.2ms) | Samples: 0

**Called by:**
- `filter` (190)

**Calls:**
- `ownTurn` (190)

### `member`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:66` | Self: 0.0% (0us) | Total: 0.0% (5.3ms) | Samples: 0

**Called by:**
- `joins` (5)

**Calls:**
- `set` (3)
- `set` (1)
- `readMember` (1)

### `drawsNothing`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2871` | Self: 0.0% (0us) | Total: 0.0% (5.5ms) | Samples: 0

**Called by:**
- `nextDrawnRow` (5)

**Calls:**
- `hidesEveryCall` (5)

### `get`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts:25` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `member` (1)

**Calls:**
- `get` (1)

### `endAssistantSegment`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11599` | Self: 0.0% (0us) | Total: 0.0% (5.7ms) | Samples: 0

**Called by:**
- `reduceEvent` (5)

**Calls:**
- `set` (3)
- `set` (1)
- `cloneObject` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:931` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `markTranscriptSummaryVersion` (1)

### `topsIncomingTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1913` | Self: 0.0% (0us) | Total: 0.0% (924us) | Samples: 0

**Called by:**
- `gridMark` (1)

**Calls:**
- `isWorkedLine` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11742` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `copyDataProperties` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11976` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (2)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3923` | Self: 0.0% (0us) | Total: 0.0% (943us) | Samples: 0

**Called by:**
- `shapeLiveTurn` (1)

**Calls:**
- `experimentArm` (1)

### `laneNotice`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts:317` | Self: 0.0% (0us) | Total: 0.0% (1.3ms) | Samples: 0

**Called by:**
- `noticeOf` (1)

**Calls:**
- `exec` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3978` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (1)

**Calls:**
- `compactedSteer` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2792` | Self: 0.0% (0us) | Total: 0.0% (12.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (6)
- `notedLiveShape` (4)

**Calls:**
- `flatIntoArrayWithCallback` (6)
- `outside` (4)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4203` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `findIndex` (1)

**Calls:**
- `isFinalAnswer` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11950` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `copyDataProperties` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11726` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `approvedPlanOf` (1)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:919` | Self: 0.0% (0us) | Total: 0.1% (15.3ms) | Samples: 0

**Called by:**
- `emitNow` (13)

**Calls:**
- `noteKeptPrefix` (6)
- `noteKeptPrefix` (2)
- `noteKeptPrefix` (2)
- `noteKeptPrefix` (2)
- `noteKeptPrefix` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3968` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (4)

**Calls:**
- `copyDataProperties` (4)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11738` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10889` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `copyDataProperties` (2)

### `showsTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:33` | Self: 0.0% (0us) | Total: 0.0% (3.6ms) | Samples: 0

**Called by:**
- `turnViewFrom` (2)
- `firstDateUnchanged` (1)

**Calls:**
- `hasTimestamp` (3)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4876` | Self: 0.0% (0us) | Total: 0.0% (8.2ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (7)

**Calls:**
- `latestRunSteps` (5)
- `latestRunSteps` (2)

### `internal:repl/node-primordials`
`internal:repl/node-primordials:2` | Self: 0.0% (0us) | Total: 0.1% (19.9ms) | Samples: 0

**Called by:**
- `anonymous` (1)

**Calls:**
- `anonymous` (1)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1376` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `turnViewFrom` (3)

**Calls:**
- `experimentArm` (2)
- `experimentArm` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9925` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `reduce` (3)

**Calls:**
- `some` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10765` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `performIteration` (2)

### `noticeOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts:81` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `appendLaneNotice` (2)

**Calls:**
- `laneNotice` (1)
- `laneNotice` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10941` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `landSteer` (1)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1488` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `foldsInOrder` (1)

### `continuationStart`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4248` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `turnClock` (2)

**Calls:**
- `some` (2)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4147` | Self: 0.0% (0us) | Total: 0.0% (1.3ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (1)

**Calls:**
- `experimentArm` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:727` | Self: 0.0% (0us) | Total: 0.0% (3.0ms) | Samples: 0

**Called by:**
- `advance` (3)

**Calls:**
- `filter` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9958` | Self: 0.0% (0us) | Total: 0.0% (3.9ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `backgroundTask` (1)
- `backgroundTask` (1)
- `backgroundTask` (1)
- `backgroundTask` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3799` | Self: 0.0% (0us) | Total: 1.2% (169.7ms) | Samples: 0

**Called by:**
- `liveTurn` (153)

**Calls:**
- `shapeLiveRows` (90)
- `shapeLiveRows` (21)
- `shapeLiveRows` (13)
- `shapeLiveRows` (10)
- `shapeLiveRows` (6)
- `shapeLiveRows` (4)
- `shapeLiveRows` (4)
- `shapeLiveRows` (1)
- `shapeLiveRows` (1)
- `shapeLiveRows` (1)
- `shapeLiveRows` (1)
- `shapeLiveRows` (1)

### `textFromContent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:288` | Self: 0.0% (0us) | Total: 0.0% (988us) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `map` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10810` | Self: 0.0% (0us) | Total: 0.0% (4.4ms) | Samples: 0

**Called by:**
- `reduce` (4)

**Calls:**
- `firstToken` (3)
- `firstToken` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12015` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `list` (1)

### `foldsInOrder`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5197` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)
- `shapeTurn` (1)

**Calls:**
- `experimentArm` (1)
- `experimentArm` (1)

### `withoutDrafts`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3583` | Self: 0.0% (0us) | Total: 0.0% (929us) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (1)

**Calls:**
- `filter` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:853` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `(module)` (3)

**Calls:**
- `say` (2)
- `say` (1)

### `turnChangedFiles`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:397` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `performIteration` (1)

### `repliesInFold`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1919` | Self: 0.0% (0us) | Total: 0.0% (902us) | Samples: 0

**Called by:**
- `some` (1)

**Calls:**
- `isVisiblyEmptyMessage` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4376` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (1)

**Calls:**
- `foregroundAgents` (1)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1377` | Self: 0.0% (0us) | Total: 0.0% (6.4ms) | Samples: 0

**Called by:**
- `turnViewFrom` (6)

**Calls:**
- `experimentArm` (3)
- `experimentArm` (2)
- `experimentArm` (1)

### `freshLayoutArrays`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4075` | Self: 0.0% (0us) | Total: 1.1% (152.1ms) | Samples: 0

**Called by:**
- `layoutConversation` (136)

**Calls:**
- `copyLayoutRows` (49)
- `copyLayoutRows` (36)
- `copyLayoutRows` (29)
- `copyLayoutRows` (21)
- `copyLayoutRows` (1)

### `addChatRowsHost`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/receiver.ts:48` | Self: 0.0% (0us) | Total: 0.0% (2.6ms) | Samples: 0

**Called by:**
- `ChatSource` (1)

**Calls:**
- `add` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10909` | Self: 0.0% (0us) | Total: 0.0% (11.5ms) | Samples: 0

**Called by:**
- `reduce` (11)

**Calls:**
- `delete` (4)
- `delete` (3)
- `delete` (2)
- `delete` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10679` | Self: 0.0% (0us) | Total: 0.0% (980us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `delete` (1)

### `shownAgentNames`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1997` | Self: 0.0% (0us) | Total: 0.0% (6.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (6)

**Calls:**
- `flatIntoArrayWithCallback` (6)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10600` | Self: 0.0% (0us) | Total: 0.0% (9.1ms) | Samples: 0

**Called by:**
- `reduce` (7)

**Calls:**
- `set` (4)
- `set` (2)
- `set` (1)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2948` | Self: 0.0% (0us) | Total: 0.0% (928us) | Samples: 0

**Called by:**
- `layoutConversation` (1)

**Calls:**
- `footerEdge` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4866` | Self: 0.0% (0us) | Total: 0.0% (970us) | Samples: 0

**Called by:**
- `shapeLiveRows` (1)

**Calls:**
- `some` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11014` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `has` (1)

### `advance`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:305` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `(anonymous)` (2)

**Calls:**
- `isTurnPrompt` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:850` | Self: 0.0% (0us) | Total: 75.2% (9.96s) | Samples: 0

**Called by:**
- `forEach` (8891)

**Calls:**
- `check` (2888)
- `check` (2158)
- `check` (1427)
- `check` (1201)
- `check` (194)
- `check` (159)
- `check` (153)
- `check` (119)
- `check` (118)
- `check` (98)
- `check` (98)
- `check` (54)
- `check` (18)
- `check` (13)
- `check` (13)
- `check` (12)
- `check` (11)
- `check` (11)
- `check` (10)
- `check` (10)
- `check` (8)
- `check` (8)
- `check` (7)
- `check` (7)
- `check` (7)
- `check` (7)
- `check` (6)
- `check` (5)
- `check` (4)
- `check` (4)
- `check` (3)
- `check` (3)
- `check` (3)
- `check` (3)
- `check` (3)
- `check` (3)
- `check` (3)
- `check` (2)
- `check` (2)
- `check` (2)
- `check` (2)
- `check` (2)
- `check` (2)
- `check` (2)
- `check` (2)
- `check` (2)
- `check` (2)
- `check` (2)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)
- `check` (1)

### `check`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:799` | Self: 0.0% (0us) | Total: 0.4% (60.7ms) | Samples: 0

**Called by:**
- `(anonymous)` (54)

**Calls:**
- `map` (54)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2403` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `filter` (2)

**Calls:**
- `drawsNoWork` (1)
- `onlyQuietThoughts` (1)

### `namedIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:873` | Self: 0.0% (0us) | Total: 0.0% (936us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `isArray` (1)

### `supersededFooters`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3544` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `some` (2)

### `turnArms`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1378` | Self: 0.0% (0us) | Total: 0.0% (6.5ms) | Samples: 0

**Called by:**
- `turnViewFrom` (6)

**Calls:**
- `experimentArm` (6)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1966` | Self: 0.0% (0us) | Total: 0.1% (14.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (13)

**Calls:**
- `answerAt` (10)
- `answerAt` (1)
- `answerAt` (1)
- `answerAt` (1)

### `say`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:321` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `forEach` (1)

### `internal:readline/interface`
`internal:readline/interface:36` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `anonymous` (1)

**Calls:**
- `anonymous` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts:260` | Self: 0.0% (0us) | Total: 0.0% (988us) | Samples: 0

**Called by:**
- `prefixFlatMap` (1)

**Calls:**
- `(anonymous)` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/scripts/chat-sim.ts:685` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Calls:**
- `summarize` (1)

### `incomingPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:366` | Self: 0.0% (0us) | Total: 0.1% (13.6ms) | Samples: 0

**Called by:**
- `reduceEvent` (12)

**Calls:**
- `promptOf` (3)
- `promptOf` (2)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)
- `promptOf` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10476` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `toolDiffs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts:31` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `mergeToolItem` (2)

**Calls:**
- `filter` (2)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:20` | Self: 0.0% (0us) | Total: 0.3% (47.6ms) | Samples: 0

**Calls:**
- `gridLength` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11922` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `copyDataProperties` (1)

### `joins`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:265` | Self: 0.0% (0us) | Total: 0.0% (8.6ms) | Samples: 0

**Called by:**
- `foldMessageRuns` (8)

**Calls:**
- `member` (5)
- `member` (3)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4570` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `codexLiveTurn` (3)

**Calls:**
- `note` (3)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11894` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `noteReadWork` (1)

### `keepsReplyRoom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2735` | Self: 0.0% (0us) | Total: 0.0% (950us) | Samples: 0

**Called by:**
- `rowEdge` (1)

**Calls:**
- `isBeforeFooter` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11969` | Self: 0.0% (0us) | Total: 0.0% (959us) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `copyDataProperties` (1)

### `dated`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4553` | Self: 0.0% (0us) | Total: 0.0% (5.3ms) | Samples: 0

**Called by:**
- `note` (3)
- `think` (1)
- `think` (1)

**Calls:**
- `hasTimestamp` (5)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5014` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `every` (1)

**Calls:**
- `trim` (1)

### `pullRequestRowKey`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:452` | Self: 0.0% (0us) | Total: 0.5% (72.0ms) | Samples: 0

**Called by:**
- `set` (67)

**Calls:**
- `rowFindings` (57)
- `replyFindings` (5)
- `rowFindings` (1)
- `replyFindings` (1)
- `rowFindings` (1)
- `rowFindings` (1)
- `rowFindings` (1)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4086` | Self: 0.0% (0us) | Total: 0.2% (39.5ms) | Samples: 0

**Called by:**
- `freshLayoutArrays` (36)

**Calls:**
- `set` (21)
- `subarray` (15)

### `turnEnd`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:623` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `record` (1)

### `AcpmuxDirectClient`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2064` | Self: 0.0% (0us) | Total: 0.0% (4.8ms) | Samples: 0

**Called by:**
- `replay` (3)

**Calls:**
- `(anonymous)` (2)
- `(anonymous)` (1)

### `withoutRelayLabelOfMessage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts:98` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `afterHead` (1)

### `codexRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4973` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `shapeAs` (4)

**Calls:**
- `shape` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` | Self: 0.0% (0us) | Total: 0.0% (7.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (6)
- `notedLiveShape` (1)

**Calls:**
- `filter` (7)

### `headsOwnTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4459` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `compactPrompt` (1)

### `shape`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4946` | Self: 0.0% (0us) | Total: 0.0% (4.0ms) | Samples: 0

**Called by:**
- `codexRuns` (4)

**Calls:**
- `keepsRow` (2)
- `some` (2)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4218` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (4)

**Calls:**
- `wallSpan` (3)
- `wallSpan` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2897` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)
- `notedLiveShape` (1)

**Calls:**
- `turnCopyParts` (2)
- `turnCopyParts` (2)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11983` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `copyDataProperties` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:849` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `(module)` (4)

**Calls:**
- `think` (4)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:513` | Self: 0.0% (0us) | Total: 0.0% (4.8ms) | Samples: 0

**Called by:**
- `turnViewFrom` (4)

**Calls:**
- `isVisiblyEmptyMessage` (2)
- `isVisiblyEmptyMessage` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2606` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `filter` (1)

### `runSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:848` | Self: 0.0% (0us) | Total: 98.1% (12.99s) | Samples: 0

**Called by:**
- `(module)` (11603)

**Calls:**
- `forEach` (11603)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2435` | Self: 0.0% (0us) | Total: 0.1% (23.5ms) | Samples: 0

**Called by:**
- `shapedTurn` (13)
- `notedLiveShape` (9)

**Calls:**
- `foldSegments` (13)
- `map` (3)
- `foldSegments` (3)
- `foldSegments` (2)
- `foldSegments` (1)

### `gridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:1900` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `layoutConversation` (3)

**Calls:**
- `noticeUnderFooter` (3)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:309` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `putOrder` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11895` | Self: 0.0% (0us) | Total: 2.2% (292.8ms) | Samples: 0

**Called by:**
- `emit` (257)

**Calls:**
- `sorted` (183)
- `sorted` (41)
- `sorted` (13)
- `sorted` (10)
- `sorted` (3)
- `sorted` (2)
- `sorted` (1)
- `sorted` (1)
- `sorted` (1)
- `sorted` (1)
- `sorted` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12016` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `emit` (1)

**Calls:**
- `listGrouped` (1)

### `retainVisibleReplies`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:515` | Self: 0.0% (0us) | Total: 0.0% (4.6ms) | Samples: 0

**Called by:**
- `turnViewFrom` (4)

**Calls:**
- `add` (4)

### `repliesIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2067` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapeTurn` (1)

**Calls:**
- `add` (1)

### `renderCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts:45` | Self: 0.0% (0us) | Total: 0.0% (5.2ms) | Samples: 0

**Called by:**
- `(anonymous)` (4)
- `(anonymous)` (1)

**Calls:**
- `readCall` (5)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2610` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `receivedAgentMessages` (1)

### `isFinalAnswer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1871` | Self: 0.0% (0us) | Total: 0.0% (4.3ms) | Samples: 0

**Called by:**
- `find` (3)
- `(anonymous)` (1)

**Calls:**
- `isReply` (4)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2359` | Self: 0.0% (0us) | Total: 0.0% (4.4ms) | Samples: 0

**Called by:**
- `shapedTurn` (4)

**Calls:**
- `isAgentPrompt` (3)
- `turnFoldStyle` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4193` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `advance` (2)

**Calls:**
- `transcriptLineRow` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2428` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `foldsAsWork` (2)
- `foldsAsWork` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4877` | Self: 0.0% (0us) | Total: 0.0% (4.3ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (4)

**Calls:**
- `shows` (2)
- `cloneObject` (2)

### `dropOrdered`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:605` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `delete` (1)

**Calls:**
- `delete` (1)

### `livesUnderHeader`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4165` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (2)

**Calls:**
- `ownSteerIn` (2)

### `liveClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4572` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `codexLiveTurn` (2)

**Calls:**
- `think` (1)
- `think` (1)

### `liveFoldHidesWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4868` | Self: 0.0% (0us) | Total: 0.0% (9.2ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (8)

**Calls:**
- `earlierRun` (3)
- `earlierRun` (2)
- `earlierRun` (2)
- `some` (1)

### `nextDrawnRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2874` | Self: 0.0% (0us) | Total: 0.0% (5.5ms) | Samples: 0

**Called by:**
- `layoutConversation` (4)
- `layoutConversation` (1)

**Calls:**
- `drawsNothing` (5)

### `incomingPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:364` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `withoutRelayLabelOfMessage` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2704` | Self: 0.0% (0us) | Total: 0.0% (5.6ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)
- `notedLiveShape` (2)

**Calls:**
- `workKey` (2)
- `workKey` (2)
- `workKey` (1)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4245` | Self: 0.0% (0us) | Total: 2.6% (354.7ms) | Samples: 0

**Called by:**
- `advance` (315)

**Calls:**
- `freshLayoutArrays` (136)
- `freshLayoutArrays` (70)
- `freshLayoutArrays` (46)
- `freshLayoutArrays` (42)
- `freshLayoutArrays` (19)
- `freshLayoutArrays` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2431` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `isVisiblyEmptyMessage` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10493` | Self: 0.0% (0us) | Total: 0.0% (960us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `copyDataProperties` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/scripts/chat-sim.ts:664` | Self: 0.0% (0us) | Total: 98.2% (13.00s) | Samples: 0

**Calls:**
- `runSimulation` (11603)
- `runSimulation` (9)

### `note`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4555` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `liveClock` (3)

**Calls:**
- `dated` (3)

### `statusEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2803` | Self: 0.0% (0us) | Total: 0.0% (5.0ms) | Samples: 0

**Called by:**
- `rowEdge` (5)

**Calls:**
- `isStatusRow` (2)
- `isStatusKind` (1)
- `isStatusKind` (1)
- `isStatusKind` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10729` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `set` (1)

### `list`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:18` | Self: 0.0% (0us) | Total: 0.0% (2.4ms) | Samples: 0

**Called by:**
- `shellCommands` (2)

**Calls:**
- `includes` (2)

### `showsTimestamp`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts:31` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (2)

**Calls:**
- `hasTimestamp` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10509` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `pasteRanges` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9949` | Self: 0.0% (0us) | Total: 0.0% (998us) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `includes` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11989` | Self: 0.0% (0us) | Total: 0.0% (1.8ms) | Samples: 0

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (2)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:557` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `reduceEvent` (3)

**Calls:**
- `dropOrdered` (1)
- `dropOrdered` (1)
- `dropOrdered` (1)

### `foldMessageRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:270` | Self: 0.0% (0us) | Total: 0.0% (8.6ms) | Samples: 0

**Called by:**
- `(anonymous)` (6)
- `shapedTurn` (2)

**Calls:**
- `joins` (8)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1411` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `get` (1)

### `say`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:320` | Self: 0.0% (0us) | Total: 0.0% (4.4ms) | Samples: 0

**Called by:**
- `longRun` (2)
- `longRun` (2)

**Calls:**
- `chunked` (3)
- `chunked` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:723` | Self: 0.0% (0us) | Total: 0.3% (41.7ms) | Samples: 0

**Called by:**
- `advance` (38)

**Calls:**
- `slice` (38)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10601` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `delete` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10680` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `readSummaryCheckpoint` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10665` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `landSteer` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:630` | Self: 0.0% (0us) | Total: 0.0% (989us) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `copyDataProperties` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11021` | Self: 0.0% (0us) | Total: 0.1% (14.7ms) | Samples: 0

**Called by:**
- `reduce` (12)

**Calls:**
- `some` (12)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4081` | Self: 0.0% (0us) | Total: 0.4% (54.6ms) | Samples: 0

**Called by:**
- `freshLayoutArrays` (49)

**Calls:**
- `subarray` (28)
- `set` (21)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11915` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `emit` (2)

**Calls:**
- `copyDataProperties` (2)

### `withoutHatEnds`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:157` | Self: 0.0% (0us) | Total: 0.0% (2.5ms) | Samples: 0

**Called by:**
- `foldBackgroundRuns` (2)

**Calls:**
- `some` (2)

### `sorted`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:914` | Self: 0.0% (0us) | Total: 0.3% (46.9ms) | Samples: 0

**Called by:**
- `emitNow` (41)

**Calls:**
- `nextSeq` (33)
- `nextSeq` (7)
- `nextSeq` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:432` | Self: 0.0% (0us) | Total: 0.0% (916us) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `startsWith` (1)

### `isAgentPrompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2154` | Self: 0.0% (0us) | Total: 0.0% (6.6ms) | Samples: 0

**Called by:**
- `shapeTurn` (3)
- `shapedTurn` (2)
- `foldsAsWork` (1)

**Calls:**
- `isReceivedLine` (6)

### `replay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2214` | Self: 0.0% (0us) | Total: 0.0% (936us) | Samples: 0

**Called by:**
- `createSimulation` (1)

**Calls:**
- `filter` (1)

### `turnFoldStyle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:69` | Self: 0.0% (0us) | Total: 0.0% (8.2ms) | Samples: 0

**Called by:**
- `turnArms` (6)
- `steeredLiveTurn` (1)
- `shapeTurn` (1)

**Calls:**
- `agentKey` (8)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:12019` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `emit` (2)

**Calls:**
- `nativeBefore` (2)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2891` | Self: 0.0% (0us) | Total: 0.0% (3.5ms) | Samples: 0

**Called by:**
- `shapedTurn` (3)

**Calls:**
- `turnChangedFiles` (1)
- `turnChangedFiles` (1)
- `turnChangedFiles` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `filter` (1)

**Calls:**
- `isToolDiscoveryNoise` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11034` | Self: 0.0% (0us) | Total: 0.5% (75.2ms) | Samples: 0

**Called by:**
- `reduce` (67)

**Calls:**
- `set` (57)
- `set` (4)
- `set` (2)
- `set` (1)
- `set` (1)
- `set` (1)
- `set` (1)

### `shapeLiveRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3972` | Self: 0.0% (0us) | Total: 0.1% (23.6ms) | Samples: 0

**Called by:**
- `shapeLiveTurn` (21)

**Calls:**
- `liveFoldHidesWork` (8)
- `liveFoldHidesWork` (7)
- `liveFoldHidesWork` (4)
- `liveFoldHidesWork` (1)
- `liveFoldHidesWork` (1)

### `paragraphs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:53` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `split` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:116` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `forEach` (3)

**Calls:**
- `set` (3)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1946` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (3)

**Calls:**
- `filter` (3)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2519` | Self: 0.0% (0us) | Total: 0.0% (969us) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `experimentArm` (1)

### `foldedRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:178` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `foldMessageRuns` (1)

**Calls:**
- `forEach` (1)

### `(anonymous)`
`/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/react/index.js:6` | Self: 0.0% (0us) | Total: 0.4% (53.8ms) | Samples: 0

**Calls:**
- `bound require` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2436` | Self: 0.0% (0us) | Total: 0.0% (1.9ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `find` (2)

### `firstDateUnchanged`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:597` | Self: 0.0% (0us) | Total: 0.0% (1.3ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `showsTimestamp` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3006` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `notedLiveShape` (1)

**Calls:**
- `foldTailTurns` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:202` | Self: 0.0% (0us) | Total: 0.0% (12.6ms) | Samples: 0

**Called by:**
- `cachedToolFindings` (12)

**Calls:**
- `filter` (12)

### `prompt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts:135` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `longRun` (1)

**Calls:**
- `newTurn` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:849` | Self: 0.0% (0us) | Total: 22.8% (3.02s) | Samples: 0

**Called by:**
- `forEach` (2706)

**Calls:**
- `advance` (1158)
- `advance` (1011)
- `advance` (488)
- `advance` (31)
- `advance` (14)
- `advance` (2)
- `advance` (1)
- `advance` (1)

### `currentLanguage`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts:79` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `liveShellLabel` (2)
- `liveWait` (1)

**Calls:**
- `followWindow` (2)
- `followWindow` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2488` | Self: 0.0% (0us) | Total: 0.0% (906us) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `experimentArm` (1)

### `ownSteerIn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4015` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `livesUnderHeader` (2)

**Calls:**
- `isVisiblyEmptyMessage` (1)
- `isVisiblyEmptyMessage` (1)

### `shapeLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:3788` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `liveTurn` (2)

**Calls:**
- `withoutReadWork` (2)

### `citeBackground`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9475` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `keys` (1)

### `(module)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/scripts/chat-sim.ts:616` | Self: 0.0% (0us) | Total: 0.1% (15.8ms) | Samples: 0

**Calls:**
- `longRun` (4)
- `longRun` (3)
- `longRun` (3)
- `longRun` (2)
- `longRun` (1)
- `longRun` (1)

### `delete`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:550` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)

**Calls:**
- `Symbol` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11046` | Self: 0.0% (0us) | Total: 1.0% (132.7ms) | Samples: 0

**Called by:**
- `reduce` (120)

**Calls:**
- `markBackgroundCall` (117)
- `markBackgroundCall` (2)
- `markBackgroundCall` (1)

### `isStatusRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2748` | Self: 0.0% (0us) | Total: 0.0% (2.9ms) | Samples: 0

**Called by:**
- `statusEdge` (2)
- `rowGridMark` (1)

**Calls:**
- `isStatusKind` (1)
- `isStatusKind` (1)
- `isStatusKind` (1)

### `outside`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2766` | Self: 0.0% (0us) | Total: 0.0% (4.2ms) | Samples: 0

**Called by:**
- `shapeTurn` (4)

**Calls:**
- `flatMap` (4)

### `mcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:54` | Self: 0.0% (0us) | Total: 0.0% (8.2ms) | Samples: 0

**Called by:**
- `subsessionCall` (8)

**Calls:**
- `readMcpCall` (7)
- `readMcpCall` (1)

### `harnessIntoStretches`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2195` | Self: 0.0% (0us) | Total: 0.0% (952us) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `filter` (1)

### `codexLiveTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4406` | Self: 0.0% (0us) | Total: 0.0% (12.1ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (11)

**Calls:**
- `liveWait` (5)
- `liveWait` (3)
- `liveWait` (1)
- `liveWait` (1)
- `liveWait` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2536` | Self: 0.0% (0us) | Total: 0.0% (981us) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `repliesOnly` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:766` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `at` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10996` | Self: 0.0% (0us) | Total: 0.2% (27.1ms) | Samples: 0

**Called by:**
- `reduce` (24)

**Calls:**
- `mergeToolItem` (12)
- `mergeToolItem` (3)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)
- `mergeToolItem` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:303` | Self: 0.0% (0us) | Total: 0.0% (913us) | Samples: 0

**Called by:**
- `cachedToolFindings` (1)

**Calls:**
- `/(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:204` | Self: 0.0% (0us) | Total: 0.0% (6.4ms) | Samples: 0

**Called by:**
- `cachedToolFindings` (6)

**Calls:**
- `filter` (6)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10597` | Self: 0.0% (0us) | Total: 0.0% (5.5ms) | Samples: 0

**Called by:**
- `reduce` (5)

**Calls:**
- `settleCompactions` (5)

### `runSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:847` | Self: 0.0% (0us) | Total: 0.0% (11.0ms) | Samples: 0

**Called by:**
- `(module)` (9)

**Calls:**
- `createSimulation` (5)
- `createSimulation` (3)
- `createSimulation` (1)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:166` | Self: 0.0% (0us) | Total: 0.0% (2.5ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)
- `shapedTurn` (1)

**Calls:**
- `withoutHatEnds` (2)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:558` | Self: 0.0% (0us) | Total: 0.0% (2.3ms) | Samples: 0

**Called by:**
- `incomingPrompt` (2)

**Calls:**
- `provenanceNotice` (2)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:846` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `(module)` (2)

**Calls:**
- `prompt` (1)
- `prompt` (1)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11723` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `formerNamesOf` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2590` | Self: 0.0% (0us) | Total: 0.1% (18.2ms) | Samples: 0

**Called by:**
- `notedLiveShape` (15)
- `shapedTurn` (2)

**Calls:**
- `startedTasks` (17)

### `publishedSummary`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11761` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `emitNow` (1)

**Calls:**
- `stuckAttention` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2026` | Self: 0.0% (0us) | Total: 0.0% (899us) | Samples: 0

**Called by:**
- `gridMark` (1)

**Calls:**
- `isStatusRow` (1)

### `createSimulation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts:243` | Self: 0.0% (0us) | Total: 0.0% (3.1ms) | Samples: 0

**Called by:**
- `runSimulation` (3)

**Calls:**
- `Map` (3)

### `liveStepGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:91` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `transcriptGap` (1)

**Calls:**
- `liveGapLook` (1)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:138` | Self: 0.0% (0us) | Total: 0.1% (13.7ms) | Samples: 0

**Called by:**
- `pullRequestSourceCommand` (12)

**Calls:**
- `list` (8)
- `list` (2)
- `list` (2)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4437` | Self: 0.0% (0us) | Total: 0.0% (970us) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `trimPreparedRows` (1)

### `drawsNoWork`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:5151` | Self: 0.0% (0us) | Total: 0.0% (925us) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `onlyQuietThoughts` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10492` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `reduce` (2)

**Calls:**
- `copyDataProperties` (2)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10347` | Self: 0.0% (0us) | Total: 0.0% (5.0ms) | Samples: 0

**Called by:**
- `reduce` (5)

**Calls:**
- `carryOpenCalls` (3)
- `carryOpenCalls` (2)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1452` | Self: 0.0% (0us) | Total: 0.0% (2.4ms) | Samples: 0

**Called by:**
- `turnViewFrom` (2)

**Calls:**
- `foldBackgroundTurns` (2)

### `reduceRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts:471` | Self: 0.0% (0us) | Total: 0.3% (52.1ms) | Samples: 0

**Called by:**
- `reduce` (47)

**Calls:**
- `runIn` (42)
- `runIn` (5)

### `nextSeq`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:945` | Self: 0.0% (0us) | Total: 0.0% (8.0ms) | Samples: 0

**Called by:**
- `sorted` (7)

**Calls:**
- `withTail` (4)
- `withTail` (3)

### `paragraphs`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:55` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `(anonymous)` (1)

**Calls:**
- `filter` (1)

### `shows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4861` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `liveFoldHidesWork` (2)
- `some` (1)

**Calls:**
- `hidesEveryCall` (3)

### `layoutConversation`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4434` | Self: 0.0% (0us) | Total: 0.0% (976us) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `copyDataProperties` (1)

### `turnClock`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4196` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapeLiveRows` (1)

**Calls:**
- `hasTimestamp` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:647` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `firstDateUnchanged` (1)

### `think`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4562` | Self: 0.0% (0us) | Total: 0.0% (989us) | Samples: 0

**Called by:**
- `liveClock` (1)

**Calls:**
- `dated` (1)

### `longRun`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts:858` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `(module)` (1)

**Calls:**
- `turnEnd` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10884` | Self: 0.0% (0us) | Total: 0.0% (9.9ms) | Samples: 0

**Called by:**
- `reduce` (9)

**Calls:**
- `set` (4)
- `set` (2)
- `set` (1)
- `set` (1)
- `set` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:938` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `findIndex` (1)

### `reduce`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9887` | Self: 0.0% (0us) | Total: 0.0% (5.8ms) | Samples: 0

**Called by:**
- `seekReplay` (5)

**Calls:**
- `namedIn` (3)
- `namedIn` (1)
- `namedIn` (1)

### `replay`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:2210` | Self: 0.0% (0us) | Total: 0.0% (4.8ms) | Samples: 0

**Called by:**
- `createSimulation` (3)

**Calls:**
- `AcpmuxDirectClient` (3)

### `shapedTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1458` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `turnViewFrom` (1)

**Calls:**
- `filter` (1)

### `shellCommands`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts:8` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `pullRequestSourceCommand` (3)

**Calls:**
- `/&&\|\\|\\|\|\$\(\|[;\n&\|()]\|(?:(?:\\[^\s]\|(?!\$\()[^\s;&\|()]))+/g` (3)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4085` | Self: 0.0% (0us) | Total: 0.2% (33.6ms) | Samples: 0

**Called by:**
- `freshLayoutArrays` (29)

**Calls:**
- `subarray` (15)
- `set` (14)

### `foldBackgroundRuns`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts:178` | Self: 0.0% (0us) | Total: 0.0% (3.3ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)
- `(anonymous)` (1)

**Calls:**
- `memberOf` (3)

### `add`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/documentPump.ts:36` | Self: 0.0% (0us) | Total: 0.0% (2.6ms) | Samples: 0

**Called by:**
- `addChatRowsHost` (1)

**Calls:**
- `add` (1)

### `liveWait`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:4635` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `codexLiveTurn` (1)

**Calls:**
- `currentLanguage` (1)

### `transcriptLineRow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:45` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `layoutConversation` (2)

**Calls:**
- `rowAirLook` (1)
- `rowAirLook` (1)

### `chatRowsNamer`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rows/host.ts:26` | Self: 0.0% (0us) | Total: 0.0% (964us) | Samples: 0

**Called by:**
- `ChatRowsHost` (1)

**Calls:**
- `getRandomValues` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2930` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (2)

**Calls:**
- `copyDataProperties` (2)

### `answeredInChat`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:9709` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `keys` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2295` | Self: 0.0% (0us) | Total: 0.0% (8.9ms) | Samples: 0

**Called by:**
- `shapedTurn` (8)

**Calls:**
- `steeredLiveTurn` (5)
- `steeredLiveTurn` (1)
- `steeredLiveTurn` (1)
- `steeredLiveTurn` (1)

### `member`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts:65` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `joins` (3)

**Calls:**
- `get` (1)
- `get` (1)
- `get` (1)

### `internal:readline/emitKeypressEvents`
`internal:readline/emitKeypressEvents:2` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `anonymous` (2)

**Calls:**
- `anonymous` (2)

### `foldSegments`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1958` | Self: 0.0% (0us) | Total: 0.0% (2.0ms) | Samples: 0

**Called by:**
- `shapeTurn` (2)

**Calls:**
- `some` (2)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2571` | Self: 0.0% (0us) | Total: 0.0% (6.1ms) | Samples: 0

**Called by:**
- `filter` (6)

**Calls:**
- `out` (5)
- `out` (1)

### `visibleToolItems`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts:21` | Self: 0.0% (0us) | Total: 0.0% (9.0ms) | Samples: 0

**Called by:**
- `hidesEveryCall` (8)

**Calls:**
- `filter` (8)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2724` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (1)

### `rowEdge`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2949` | Self: 0.0% (0us) | Total: 0.0% (2.1ms) | Samples: 0

**Called by:**
- `layoutConversation` (1)
- `layoutConversation` (1)

**Calls:**
- `keepsReplyRoom` (1)
- `keepsReplyRoom` (1)

### `(anonymous)`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2781` | Self: 0.0% (0us) | Total: 0.0% (2.4ms) | Samples: 0

**Called by:**
- `flatIntoArrayWithCallback` (1)

**Calls:**
- `renderRows` (1)

### `copyLayoutRows`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:4083` | Self: 0.0% (0us) | Total: 0.1% (23.0ms) | Samples: 0

**Called by:**
- `freshLayoutArrays` (21)

**Calls:**
- `subarray` (11)
- `set` (10)

### `answerAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1797` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `foldSegments` (1)

**Calls:**
- `some` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2963` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `shapedTurn` (1)

**Calls:**
- `copyDataProperties` (1)

### `emitNow`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:11911` | Self: 0.0% (0us) | Total: 0.0% (2.2ms) | Samples: 0

**Called by:**
- `emit` (2)

**Calls:**
- `takeChangedProgress` (1)
- `takeChangedProgress` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10531` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `reduce` (1)

**Calls:**
- `promptRoot` (1)

### `turnFoldStyle`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnFoldStyle.ts:70` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `steeredLiveTurn` (1)

**Calls:**
- `claudeInPlace` (1)

### `rowGridMark`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts:2023` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `gridMark` (1)

**Calls:**
- `isLiveThought` (1)

### `shapeTurn`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:2574` | Self: 0.0% (0us) | Total: 0.0% (7.4ms) | Samples: 0

**Called by:**
- `shapedTurn` (6)
- `notedLiveShape` (1)

**Calls:**
- `filter` (3)
- `flatMap` (3)
- `flatIntoArrayWithCallback` (1)

### `tailGap`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts:392` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `layoutConversation` (1)

**Calls:**
- `liveGapLook` (1)

### `unsentTaken`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:13260` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `reduceEvent` (1)

**Calls:**
- `has` (1)

### `mcpCall`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts:43` | Self: 0.0% (0us) | Total: 0.0% (3.4ms) | Samples: 0

**Called by:**
- `subsessionCall` (3)

**Calls:**
- `get` (3)

### `set`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts:335` | Self: 0.0% (0us) | Total: 0.0% (3.2ms) | Samples: 0

**Called by:**
- `reduceEvent` (2)
- `reduceEvent` (1)

**Calls:**
- `note` (3)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10380` | Self: 0.0% (0us) | Total: 0.1% (16.9ms) | Samples: 0

**Called by:**
- `reduce` (15)

**Calls:**
- `incomingPrompt` (12)
- `incomingContext` (1)
- `incomingPrompt` (1)
- `withSender` (1)

### `promptOf`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts:449` | Self: 0.0% (0us) | Total: 0.0% (1.1ms) | Samples: 0

**Called by:**
- `incomingPrompt` (1)

**Calls:**
- `lineOriginOf` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:974` | Self: 0.0% (0us) | Total: 0.0% (6.2ms) | Samples: 0

**Called by:**
- `advance` (6)

**Calls:**
- `settleNextSteps` (2)
- `settleNextSteps` (2)
- `min` (1)
- `settleNextSteps` (1)

### `answerAt`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1799` | Self: 0.0% (0us) | Total: 0.0% (928us) | Samples: 0

**Called by:**
- `foldSegments` (1)

**Calls:**
- `some` (1)

### `isReply`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:1870` | Self: 0.0% (0us) | Total: 0.0% (5.5ms) | Samples: 0

**Called by:**
- `isFinalAnswer` (4)
- `(anonymous)` (1)

**Calls:**
- `isVisiblyEmptyText` (2)
- `isVisiblyEmptyText` (2)
- `isVisiblyEmptyText` (1)

### `turnViewFrom`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts:800` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `advance` (1)

**Calls:**
- `some` (1)

### `reduceEvent`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts:10953` | Self: 0.0% (0us) | Total: 0.1% (18.8ms) | Samples: 0

**Called by:**
- `reduce` (17)

**Calls:**
- `appendThought` (10)
- `appendThought` (7)

### `preserveScrollAnchorTop`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/scrollAnchor.ts:84` | Self: 0.0% (0us) | Total: 0.0% (1.2ms) | Samples: 0

**Called by:**
- `check` (1)

**Calls:**
- `firstVisible` (1)

### `toolFindings`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts:301` | Self: 0.0% (0us) | Total: 0.0% (1.0ms) | Samples: 0

**Called by:**
- `cachedToolFindings` (1)

**Calls:**
- `matchAll` (1)

### `checkIntegrity`
`/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts:76` | Self: 0.0% (0us) | Total: 0.1% (16.9ms) | Samples: 0

**Called by:**
- `check` (15)

**Calls:**
- `forEach` (15)

## Files

| Self% | Self | File |
|------:|-----:|------|
| 72.0% | 9.54s | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/run.ts` |
| 6.4% | 850.1ms | `[native code]` |
| 5.6% | 754.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turns.ts` |
| 5.2% | 693.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/model.ts` |
| 2.9% | 387.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct.ts` |
| 2.1% | 284.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/orderedRows.ts` |
| 0.6% | 84.0ms | `node:fs` |
| 0.4% | 64.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/prefixFlatMap.ts` |
| 0.4% | 54.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/experiment.ts` |
| 0.3% | 47.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentRuns.ts` |
| 0.3% | 46.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowSeq.ts` |
| 0.2% | 37.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/subagentFold.ts` |
| 0.2% | 37.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/transcriptPullRequests.ts` |
| 0.2% | 32.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messageRuns.ts` |
| 0.2% | 27.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/visibleMessage.ts` |
| 0.1% | 23.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundRuns.ts` |
| 0.1% | 21.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/toolItems.ts` |
| 0.1% | 19.9ms | `internal:primordials` |
| 0.1% | 16.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/transcriptGrid.ts` |
| 0.1% | 13.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/integrity.ts` |
| 0.1% | 13.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/script.ts` |
| 0.1% | 13.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/summary/shellCommands.ts` |
| 0.0% | 11.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowChanges.ts` |
| 0.0% | 10.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/incomingMessage.ts` |
| 0.0% | 9.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/waterfallSpans.ts` |
| 0.0% | 9.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/runParts.ts` |
| 0.0% | 8.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/agentKey.ts` |
| 0.0% | 8.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/timestamps.ts` |
| 0.0% | 7.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/shared/rowMemo.ts` |
| 0.0% | 6.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/agentProgressSource.ts` |
| 0.0% | 6.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/backgroundTurns.ts` |
| 0.0% | 6.8ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/messagePlacement.ts` |
| 0.0% | 6.7ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/sessionUpdates.ts` |
| 0.0% | 6.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneNoticeBatches.ts` |
| 0.0% | 6.6ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/thoughts.ts` |
| 0.0% | 6.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/rowUpdates.ts` |
| 0.0% | 4.5ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/i18n.ts` |
| 0.0% | 4.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/actionTrace.ts` |
| 0.0% | 4.4ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/subagents/runningTray.ts` |
| 0.0% | 4.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/turnCopy.ts` |
| 0.0% | 4.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpPresentation.ts` |
| 0.0% | 4.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/subsessionCalls.ts` |
| 0.0% | 3.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/layoutCases.ts` |
| 0.0% | 3.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/experiments/hostSettings.ts` |
| 0.0% | 3.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/renderCall.ts` |
| 0.0% | 2.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/mcpCalls.ts` |
| 0.0% | 2.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/needsYou/asks.ts` |
| 0.0% | 2.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/wrapUp.ts` |
| 0.0% | 1.9ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/toolGroups.ts` |
| 0.0% | 1.3ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/taskLines.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/agentNotice.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/scrollAnchor.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sim/scenarios.ts` |
| 0.0% | 1.2ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/inlinePrompt.ts` |
| 0.0% | 1.1ms | `/home/cmux/.cache/cmux-projection/wt/manaflow-ai/cmux/lane--pt-b6f406e5d8-chatsim-26990c5760/real/webviews/node_modules/marked/lib/marked.esm.js` |
| 0.0% | 1.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/promptCollapse.ts` |
| 0.0% | 1.1ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/changes/turnCheckpointSource.ts` |
| 0.0% | 1.1ms | `node:events` |
| 0.0% | 1.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/approvedPlan.ts` |
| 0.0% | 1.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/sessionList.ts` |
| 0.0% | 1.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/relayEnvelope.ts` |
| 0.0% | 1.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/direct/records.ts` |
| 0.0% | 1.0ms | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/loopEpisode.ts` |
| 0.0% | 942us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/autoSession/autoSession.ts` |
| 0.0% | 928us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/hiddenTools.ts` |
| 0.0% | 902us | `/mnt/lane-data/checkouts/cmux/lane--pt-b6f406e5d8-chatsim/webviews/src/agent-session/acpmux/conversation/laneReport.ts` |
